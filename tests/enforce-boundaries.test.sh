#!/usr/bin/env bash
# Unit tests for both boundary-enforcement adapters:
#   1. dist/claude/hooks/enforce-agent-boundaries.sh (Claude PreToolUse hook)
#   2. dist/opencode/plugins/enforce-boundaries/evaluator.ts (OpenCode V2 plugin evaluator)
set -euo pipefail

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

export TMPDIR="$tmp"
export HOME="$tmp"

echo "**🤖 Agent — Progress**" > "$tmp/progress1.md"
echo "**🤖 Agent — Progress (Follow-up round 1)**" > "$tmp/progress2.md"
echo "**🤖 Claude — Progress**" > "$tmp/legacy.md"
echo "**🤖 Agent — Plan**" > "$tmp/plan.md"

root="$(cd "$(dirname "$0")/.." && pwd)"
python3 "$root/scripts/build-harness.py" >/dev/null

claude_hook="$root/dist/claude/hooks/enforce-agent-boundaries.sh"
opencode_eval="$root/dist/opencode/plugins/enforce-boundaries/evaluator.ts"
opencode_boundaries="$root/dist/opencode/plugins/enforce-boundaries/boundaries.json"

fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

# Find a TypeScript runtime (bun, embedded Bun in opencode binary, or node >= 22.6).
run_ts() {
  local script_file="$1"
  shift
  if command -v bun >/dev/null 2>&1; then
    bun "$script_file" "$@"
  elif command -v opencode >/dev/null 2>&1 && BUN_BE_BUN=1 "$(command -v opencode)" -e "1" >/dev/null 2>&1; then
    BUN_BE_BUN=1 "$(command -v opencode)" "$script_file" "$@"
  elif command -v node >/dev/null 2>&1; then
    node --experimental-strip-types "$script_file" "$@"
  else
    echo "error: no TypeScript runtime found (need bun, opencode, or node)" >&2
    return 99
  fi
}

# Shared test matrix:
# label | agent_type | agent_id | claude_cwd | oc_cwd | claude_tool | oc_action | path | command | want (allow|deny|force_allow)
cases=(
  # Own agent-memory write (force-allowed in Claude, allowed in OpenCode)
  "own agent-memory write allowed|project-orchestrator|ag_1|/repo|/repo|Write|write|.claude/agent-memory/project-orchestrator/MEMORY.md||claude_force_allow"
  "other agent-memory write denied for orchestrator|project-orchestrator|ag_1|/repo|/repo|Write|write|/repo/.claude/agent-memory/senior-engineer/MEMORY.md||deny"

  # project-orchestrator
  "orchestrator read markdown allowed|project-orchestrator|ag_1|/repo|/repo|Read|read|/repo/README.md||allow"
  "orchestrator read nested markdown allowed|project-orchestrator|ag_1|/repo|/repo|Read|read|/repo/services/api/NOTES.md||allow"
  "orchestrator read non-md asset in docs allowed|project-orchestrator|ag_1|/repo|/repo|Read|read|/repo/docs/diagram.png||allow"
  "orchestrator read non-md asset in plans allowed|project-orchestrator|ag_1|/repo|/repo|Read|read|/repo/plans/schema.json||allow"
  "orchestrator read python source denied|project-orchestrator|ag_1|/repo|/repo|Read|read|/repo/textstats/core.py||deny"
  "orchestrator read notebook denied|project-orchestrator|ag_1|/repo|/repo|Read|read|/repo/notebooks/eda.ipynb||deny"
  "orchestrator write plans allowed|project-orchestrator|ag_1|/repo|/repo|Edit|edit|/repo/plans/OPEN_WORK.md||allow"
  "orchestrator write CLAUDE.md allowed|project-orchestrator|ag_1|/repo|/repo|Edit|edit|/repo/CLAUDE.md||allow"
  "orchestrator write AGENTS.md allowed|project-orchestrator|ag_1|/repo|/repo|Edit|edit|/repo/AGENTS.md||allow"
  "orchestrator write /tmp scratch allowed|project-orchestrator|ag_1|/repo|/repo|Write|write|/tmp/task-1/fields.json||allow"
  "orchestrator write source denied|project-orchestrator|ag_1|/repo|/repo|Edit|edit|/repo/textstats/core.py||deny"
  "orchestrator write README denied|project-orchestrator|ag_1|/repo|/repo|Edit|edit|/repo/README.md||deny"
  "orchestrator shell wc -l allowed|project-orchestrator|ag_1|/repo|/repo|Bash|shell||wc -l textstats/core.py|allow"
  "orchestrator shell tmp heredoc allowed|project-orchestrator|ag_1|/repo|/repo|Bash|shell||cat > /tmp/task/issue.md <<'EOF'|allow"
  "orchestrator shell cat source denied|project-orchestrator|ag_1|/repo|/repo|Bash|shell||cat textstats/core.py|deny"
  "orchestrator shell rg source denied|project-orchestrator|ag_1|/repo|/repo|Bash|shell||rg def textstats/core.py|deny"
  "orchestrator shell git show source denied|project-orchestrator|ag_1|/repo|/repo|Bash|shell||git show HEAD:textstats/core.py|deny"

  # senior-engineer
  "senior-engineer write code allowed|senior-engineer|ag_2|/repo|/repo|Edit|edit|/repo/textstats/cli.py||allow"
  "senior-engineer write test allowed|senior-engineer|ag_2|/repo|/repo|Write|write|/repo/tests/test_cli.py||allow"
  "senior-engineer write README denied|senior-engineer|ag_2|/repo|/repo|Edit|edit|/repo/README.md||deny"
  "senior-engineer write nested README denied|senior-engineer|ag_2|/repo|/repo|Edit|edit|/repo/pipelines/README.md||deny"
  "senior-engineer write docs denied|senior-engineer|ag_2|/repo|/repo|Write|write|/repo/docs/guide.md||deny"
  "senior-engineer write nested docs denied|senior-engineer|ag_2|/repo|/repo|Write|write|/repo/services/api/docs/guide.md||deny"
  "senior-engineer write plans denied|senior-engineer|ag_2|/repo|/repo|Edit|edit|/repo/plans/OPEN_WORK.md||deny"
  "senior-engineer write CLAUDE.md denied|senior-engineer|ag_2|/repo|/repo|Edit|edit|/repo/CLAUDE.md||deny"
  "senior-engineer write AGENTS.md denied|senior-engineer|ag_2|/repo|/repo|Edit|edit|/repo/AGENTS.md||deny"

  # junior-engineer
  "junior-engineer read source allowed|junior-engineer|ag_3|/repo|/repo|Read|read|/repo/textstats/core.py||allow"
  "junior-engineer write source denied|junior-engineer|ag_3|/repo|/repo|Edit|edit|/repo/textstats/core.py||deny"
  "junior-engineer write /tmp denied|junior-engineer|ag_3|/repo|/repo|Write|write|/tmp/task/out.txt||deny"
  "junior-engineer shell git diff allowed|junior-engineer|ag_3|/repo|/repo|Bash|shell||git diff HEAD|allow"
  "junior-engineer shell rm denied|junior-engineer|ag_3|/repo|/repo|Bash|shell||rm textstats/core.py|deny"

  # code-reviewer
  "code-reviewer read source allowed|code-reviewer|ag_4|/repo|/repo|Read|read|/repo/textstats/core.py||allow"
  "code-reviewer shell ruff check allowed|code-reviewer|ag_4|/repo|/repo|Bash|shell||ruff check .|allow"
  "code-reviewer shell pytest allowed|code-reviewer|ag_4|/repo|/repo|Bash|shell||pytest -q 2>&1|allow"
  "code-reviewer shell ruff --fix denied|code-reviewer|ag_4|/repo|/repo|Bash|shell||ruff check --fix .|deny"
  "code-reviewer shell git commit denied|code-reviewer|ag_4|/repo|/repo|Bash|shell||git commit -m fix|deny"
  "code-reviewer shell sed -i denied|code-reviewer|ag_4|/repo|/repo|Bash|shell||sed -i 's/a/b/' textstats/core.py|deny"
  "code-reviewer shell redirect denied|code-reviewer|ag_4|/repo|/repo|Bash|shell||echo hi > textstats/core.py|deny"

  # technical-writer
  "technical-writer write root README allowed|technical-writer|ag_5|/repo|/repo|Edit|edit|/repo/README.md||allow"
  "technical-writer write nested README allowed|technical-writer|ag_5|/repo|/repo|Edit|edit|/repo/pipelines/README.md||allow"
  "technical-writer write docs allowed|technical-writer|ag_5|/repo|/repo|Write|write|/repo/docs/ci.md||allow"
  "technical-writer write plans/README.md denied|technical-writer|ag_5|/repo|/repo|Edit|edit|/repo/plans/README.md||deny"
  "technical-writer write CLAUDE.md denied|technical-writer|ag_5|/repo|/repo|Edit|edit|/repo/CLAUDE.md||deny"
  "technical-writer write AGENTS.md denied|technical-writer|ag_5|/repo|/repo|Edit|edit|/repo/AGENTS.md||deny"
  "technical-writer write source denied|technical-writer|ag_5|/repo|/repo|Edit|edit|/repo/textstats/core.py||deny"
  "technical-writer write /tmp non-doc denied|technical-writer|ag_5|/repo|/repo|Write|write|/tmp/scratch.txt||deny"
  "technical-writer shell sed -i denied|technical-writer|ag_5|/repo|/repo|Bash|shell||sed -i 's/a/b/' textstats/core.py|deny"

  # web-researcher
  "web-researcher read denied|web-researcher|ag_6|/repo|/repo|Read|read|/repo/README.md||deny"
  "web-researcher write denied|web-researcher|ag_6|/repo|/repo|Write|write|/tmp/x.txt||deny"
  "web-researcher shell denied|web-researcher|ag_6|/repo|/repo|Bash|shell||ls -la|deny"

  # Worktree coordinator rule (root/primary session inside worktree vs normal checkout)
  "worktree coordinator source edit denied|||/repo/.claude/worktrees/wt1|/repo/.opencode/worktrees/wt1|Edit|edit|WORKTREE/textstats/core.py||deny"
  "worktree coordinator /tmp scratch write allowed|||/repo/.claude/worktrees/wt1|/repo/.opencode/worktrees/wt1|Write|write|/tmp/feat-1/pr_body.md||allow"
  "worktree coordinator plans edit allowed|||/repo/.claude/worktrees/wt1|/repo/.opencode/worktrees/wt1|Edit|edit|WORKTREE/plans/OPEN_WORK.md||allow"
  "worktree coordinator docs edit allowed|||/repo/.claude/worktrees/wt1|/repo/.opencode/worktrees/wt1|Edit|edit|WORKTREE/docs/guide.md||allow"
  # Fail-closed: a subagent without a boundaries rule gets the same worktree guard
  "unruled subagent worktree source edit denied|general-purpose|ag_9|/repo/.claude/worktrees/wt1|/repo/.opencode/worktrees/wt1|Edit|edit|WORKTREE/textstats/core.py||deny"
  "unruled subagent worktree /tmp write allowed|general-purpose|ag_9|/repo/.claude/worktrees/wt1|/repo/.opencode/worktrees/wt1|Write|write|/tmp/feat-1/notes.md||allow"
  "unruled subagent worktree docs write allowed|general-purpose|ag_9|/repo/.claude/worktrees/wt1|/repo/.opencode/worktrees/wt1|Write|write|WORKTREE/docs/guide.md||allow"
  "unruled subagent normal repo edit allowed|general-purpose|ag_9|/repo|/repo|Edit|edit|/repo/textstats/core.py||allow"
  "normal repo root primary edit allowed (small-task exception)|||/repo|/repo|Edit|edit|/repo/textstats/core.py||allow"

  # Progress PR Comment Guard
  "progress guard pr comment body file deny|||/repo|/repo|Bash|shell||gh pr comment 155 --body-file $tmp/progress1.md|deny"
  "progress guard pr comment body file = deny|||/repo|/repo|Bash|shell||gh pr comment 155 --body-file=$tmp/progress2.md|deny"
  "progress guard pr comment inline body deny|||/repo|/repo|Bash|shell||gh pr comment 155 --body \"**🤖 Agent — Progress**\"|deny"
  "progress guard pr comment heredoc bypass deny|||/repo|/repo|Bash|shell||gh pr comment 155 -F - <<'EOF'\n**🤖 Agent — Progress**\nEOF|deny"
  "progress guard non gh file write allow|||/repo|/repo|Bash|shell||cat > /tmp/progress.md <<'EOF'\n**🤖 Agent — Progress**\nEOF|allow"
  "progress guard pr comment legacy file deny|||/repo|/repo|Bash|shell||gh pr comment 155 --body-file $tmp/legacy.md|deny"
  "progress guard chained gh pr comment deny|||/repo|/repo|Bash|shell||true && gh --repo owner/repo pr comment 155 -F $tmp/progress1.md|deny"
  "progress guard pr comment plan allowed|||/repo|/repo|Bash|shell||gh pr comment 155 --body-file $tmp/plan.md|allow"
  "progress guard tick-progress allowed|||/repo|/repo|Bash|shell||../../scripts/tick-progress.sh --upsert owner/repo 155 $tmp/progress1.md|allow"
)



# 1. Test Claude Bash hook
for row in "${cases[@]}"; do
  IFS='|' read -r label agent agent_id claude_cwd oc_cwd claude_tool oc_action raw_path cmd want <<<"$row"
  c_path="${raw_path/#WORKTREE/$claude_cwd}"
  if [[ "$c_path" == ".claude/"* ]]; then
    c_path="$claude_cwd/$c_path"
  fi
  payload="$(jq -cn \
    --arg tool "$claude_tool" \
    --arg agent "$agent" \
    --arg aid "$agent_id" \
    --arg cwd "$claude_cwd" \
    --arg fp "$c_path" \
    --arg cmd "$cmd" \
    '{tool_name: $tool, agent_type: $agent, agent_id: $aid, cwd: $cwd, tool_input: {file_path: $fp, command: $cmd}}')"

  rc=0
  out="$("$claude_hook" <<<"$payload" 2>"$tmp/claude.err")" || rc=$?
  case "$want" in
    allow)
      if [[ "$rc" -eq 0 ]]; then ok "[claude] $label"; else bad "[claude] $label (rc=$rc, err=$(cat "$tmp/claude.err"))"; fi
      ;;
    claude_force_allow)
      if [[ "$rc" -eq 0 ]] && jq -e '.hookSpecificOutput.permissionDecision == "allow"' <<<"$out" >/dev/null 2>&1; then
        ok "[claude] $label"
      else
        bad "[claude] $label (rc=$rc, out=$out)"
      fi
      ;;
    deny)
      if [[ "$rc" -eq 2 && -s "$tmp/claude.err" ]]; then ok "[claude] $label"; else bad "[claude] $label (wanted rc=2, got rc=$rc)"; fi
      ;;
  esac
done

# 2. Test OpenCode TypeScript evaluator on the exact same fixture matrix + relative paths & search/subagent guards
cat >"$tmp/run-oc-tests.ts" <<'TS'
import { evaluateBoundary, loadBoundaries } from "EVAL_PATH"

const boundaries = loadBoundaries("BOUNDARIES_PATH")
const rows: Array<{
  label: string
  agent: string
  isPrimary: boolean
  cwd: string
  action: string
  path: string
  command: string
  pattern?: string
  targetSubagent?: string
  skillActive?: boolean
  wantAllowed: boolean
}> = JSON.parse(process.argv[2]!)

let failed = 0
for (const r of rows) {
  const res = evaluateBoundary(boundaries, {
    agent: r.agent || undefined,
    isPrimarySession: r.isPrimary,
    cwd: r.cwd,
    action: r.action,
    path: r.path || undefined,
    command: r.command || undefined,
    pattern: r.pattern,
    targetSubagent: r.targetSubagent,
    skillActive: r.skillActive,
  })
  if (res.allowed === r.wantAllowed) {
    console.log(`ok   [opencode] ${r.label}`)
  } else {
    console.log(
      `FAIL [opencode] ${r.label} (got allowed=${res.allowed}, reason=${res.reason ?? "none"})`,
    )
    failed = 1
  }
}
process.exit(failed)
TS

sed -i.bak \
  -e "s|EVAL_PATH|$opencode_eval|g" \
  -e "s|BOUNDARIES_PATH|$opencode_boundaries|g" \
  "$tmp/run-oc-tests.ts"

oc_json="[]"
for row in "${cases[@]}"; do
  IFS='|' read -r label agent agent_id claude_cwd oc_cwd claude_tool oc_action raw_path cmd want <<<"$row"
  o_path="${raw_path/#WORKTREE/$oc_cwd}"
  if [[ "$o_path" == ".claude/agent-memory/"* ]]; then
    o_path="$oc_cwd/${o_path/.claude/.opencode}"
  fi
  want_bool=true
  [[ "$want" == "deny" ]] && want_bool=false
  is_primary=false
  [[ -z "$agent_id" ]] && is_primary=true
  oc_json="$(jq -c \
    --arg label "$label" \
    --arg agent "$agent" \
    --argjson isPrimary "$is_primary" \
    --arg cwd "$oc_cwd" \
    --arg action "$oc_action" \
    --arg path "$o_path" \
    --arg command "$cmd" \
    --argjson wantAllowed "$want_bool" \
    '. + [{label: $label, agent: $agent, isPrimary: $isPrimary, cwd: $cwd, action: $action, path: $path, command: $command, wantAllowed: $wantAllowed}]' \
    <<<"$oc_json")"
done

# Add OpenCode-specific relative-path, search-pattern, and subagent cases
oc_json="$(jq -c '. + [
  {label: "relative source read denied for orchestrator", agent: "project-orchestrator", isPrimary: false, cwd: "/repo", action: "read", path: "textstats/core.py", command: "", wantAllowed: false},
  {label: "relative markdown read allowed for orchestrator", agent: "project-orchestrator", isPrimary: false, cwd: "/repo", action: "read", path: "plans/OPEN_WORK.md", command: "", wantAllowed: true},
  {label: "grep with *.py include denied for orchestrator", agent: "project-orchestrator", isPrimary: false, cwd: "/repo", action: "grep", path: ".", pattern: "*.py", command: "", wantAllowed: false},
  {label: "glob for **/*.md allowed for orchestrator", agent: "project-orchestrator", isPrimary: false, cwd: "/repo", action: "glob", path: ".", pattern: "**/*.md", command: "", wantAllowed: true},
  {label: "worktree coordinator relative source edit denied", agent: "build", isPrimary: true, cwd: "/repo/.opencode/worktrees/wt1", action: "edit", path: "textstats/core.py", command: "", wantAllowed: false},
  {label: "orchestrator allowed subagent junior-engineer", agent: "project-orchestrator", isPrimary: false, cwd: "/repo", action: "subagent", path: "", command: "", targetSubagent: "junior-engineer", wantAllowed: true},
  {label: "senior-engineer denied spawning subagent", agent: "senior-engineer", isPrimary: false, cwd: "/repo", action: "subagent", path: "", command: "", targetSubagent: "junior-engineer", wantAllowed: false},
  {label: "orchestrator denied spawning general", agent: "project-orchestrator", isPrimary: false, cwd: "/repo", action: "subagent", path: "", command: "", targetSubagent: "general", wantAllowed: false},
  {label: "orchestrator denied spawning explore", agent: "project-orchestrator", isPrimary: false, cwd: "/repo", action: "subagent", path: "", command: "", targetSubagent: "explore", wantAllowed: false},
  {label: "liaison denied spawning general", agent: "liaison", isPrimary: true, cwd: "/repo", action: "subagent", path: "", command: "", targetSubagent: "general", skillActive: true, wantAllowed: false},
  {label: "unruled agent denied spawning explore", agent: "other", isPrimary: false, cwd: "/repo", action: "subagent", path: "", command: "", targetSubagent: "explore", wantAllowed: false},
  {label: "liaison allowed spawning project-orchestrator", agent: "liaison", isPrimary: true, cwd: "/repo", action: "subagent", path: "", command: "", targetSubagent: "project-orchestrator", skillActive: true, wantAllowed: true},
  {label: "general (builtin) worktree source edit denied", agent: "general", isPrimary: false, cwd: "/repo/.opencode/worktrees/wt1", action: "edit", path: "textstats/core.py", command: "", wantAllowed: false},
  {label: "explore (builtin) worktree source edit denied", agent: "explore", isPrimary: false, cwd: "/repo/.opencode/worktrees/wt1", action: "edit", path: "textstats/core.py", command: "", wantAllowed: false},
  {label: "general (builtin) worktree /tmp write allowed", agent: "general", isPrimary: false, cwd: "/repo/.opencode/worktrees/wt1", action: "write", path: "/tmp/x/notes.md", command: "", wantAllowed: true},
  {label: "explore (builtin) worktree docs write allowed", agent: "explore", isPrimary: false, cwd: "/repo/.opencode/worktrees/wt1", action: "write", path: "docs/guide.md", command: "", wantAllowed: true},
  {label: "liaison read python skill active denied", agent: "liaison", isPrimary: true, cwd: "/repo", action: "read", path: "/repo/textstats/core.py", command: "", skillActive: true, wantAllowed: false},
  {label: "liaison read python skill inactive allowed", agent: "liaison", isPrimary: true, cwd: "/repo", action: "read", path: "/repo/textstats/core.py", command: "", skillActive: false, wantAllowed: true},
  {label: "liaison web skill inactive allowed", agent: "liaison", isPrimary: true, cwd: "/repo", action: "webfetch", path: "", command: "", skillActive: false, wantAllowed: true},
  {label: "liaison web skill active denied", agent: "liaison", isPrimary: true, cwd: "/repo", action: "webfetch", path: "", command: "", skillActive: true, wantAllowed: false},
  {label: "liaison spawning junior-engineer skill inactive allowed", agent: "liaison", isPrimary: true, cwd: "/repo", action: "subagent", path: "", command: "", targetSubagent: "junior-engineer", skillActive: false, wantAllowed: true},
  {label: "liaison read markdown skill active allowed", agent: "liaison", isPrimary: true, cwd: "/repo", action: "read", path: "/repo/README.md", command: "", skillActive: true, wantAllowed: true},
  {label: "liaison shell cat source skill active denied", agent: "liaison", isPrimary: true, cwd: "/repo", action: "shell", path: "", command: "cat textstats/core.py", skillActive: true, wantAllowed: false},
  {label: "liaison worktree source edit skill active denied", agent: "liaison", isPrimary: true, cwd: "/repo/.opencode/worktrees/wt1", action: "edit", path: "textstats/core.py", command: "", skillActive: true, wantAllowed: false},
  {label: "liaison worktree source edit skill inactive denied", agent: "liaison", isPrimary: true, cwd: "/repo/.opencode/worktrees/wt1", action: "edit", path: "textstats/core.py", command: "", skillActive: false, wantAllowed: false},
  {label: "liaison worktree /tmp write skill active allowed", agent: "liaison", isPrimary: true, cwd: "/repo/.opencode/worktrees/wt1", action: "write", path: "/tmp/feat-1/pr_body.md", command: "", skillActive: true, wantAllowed: true}
]' <<<"$oc_json")"

if ! run_ts "$tmp/run-oc-tests.ts" "$oc_json"; then
  fail=1
fi

# 3. OpenCode worktree-tool guard (#178): subagents may not create, remove or move worktrees.
cat >"$tmp/run-wt-tests.ts" <<'TS'
import { loadBoundaries, prunedToolsForAgent } from "EVAL_PATH"
import { worktreeToolDenial } from "WT_PATH"

const b = loadBoundaries("BOUNDARIES_PATH")
const create = 'const wt = await tools.opencode.worktree_create({ name: "x" })'
const move = 'await tools.opencode.session.move({ directory: "/x" })'
const remove = 'await tools.opencode.worktree_remove({ directory: "/x" })'
const cases: Array<[string, string, string, Record<string, unknown>, boolean]> = [
  ["senior-engineer execute worktree_create denied", "senior-engineer", "execute", { code: create }, true],
  ["senior-engineer execute session.move denied", "senior-engineer", "execute", { code: move }, true],
  ["senior-engineer execute worktree_remove denied", "senior-engineer", "execute", { code: remove }, true],
  ["senior-engineer direct worktree_create denied", "senior-engineer", "worktree_create", {}, true],
  ["senior-engineer nested opencode_worktree_remove denied", "senior-engineer", "opencode_worktree_remove", {}, true],
  ["senior-engineer direct session move denied", "senior-engineer", "opencode_session_move", {}, true],
  ["senior-engineer execute benign code allowed", "senior-engineer", "execute", { code: "return 1 + 1" }, false],
  ["unruled general execute worktree_create denied", "general", "execute", { code: create }, true],
  ["liaison execute worktree_create allowed", "liaison", "execute", { code: create }, false],
  ["liaison direct worktree tool allowed", "liaison", "worktree_create", {}, false],
  ["build (hidden primary) execute worktree_create allowed", "build", "execute", { code: create }, false],
]
let failed = 0
for (const [label, agent, tool, input, wantDeny] of cases) {
  const denied = worktreeToolDenial(b, agent, tool, input) !== undefined
  if (denied === wantDeny) console.log(`ok   [opencode] ${label}`)
  else {
    console.log(`FAIL [opencode] ${label} (denied=${denied})`)
    failed = 1
  }
}
const tools = ["read", "grep", "webfetch", "worktree_create", "opencode_worktree_remove"]
const pruneChecks: Array<[string, string, boolean | undefined, string[]]> = [
  ["senior-engineer pruned of worktree tools", "senior-engineer", undefined, ["worktree_create", "opencode_worktree_remove"]],
  ["liaison skill inactive pruned of nothing", "liaison", false, []],
  ["liaison skill active pruned of grep and webfetch only", "liaison", true, ["grep", "webfetch"]],
]
for (const [label, agent, active, want] of pruneChecks) {
  const got = prunedToolsForAgent(b, agent, tools, active).sort()
  if (JSON.stringify(got) === JSON.stringify([...want].sort())) console.log(`ok   [opencode] ${label}`)
  else {
    console.log(`FAIL [opencode] ${label} (got ${JSON.stringify(got)})`)
    failed = 1
  }
}
process.exit(failed)
TS
sed -i.bak \
  -e "s|EVAL_PATH|$opencode_eval|g" \
  -e "s|WT_PATH|$root/dist/opencode/plugins/enforce-boundaries/worktree-tools.ts|g" \
  -e "s|BOUNDARIES_PATH|$opencode_boundaries|g" \
  "$tmp/run-wt-tests.ts"
if ! run_ts "$tmp/run-wt-tests.ts"; then
  fail=1
fi

exit "$fail"
