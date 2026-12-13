# Sol's Agentic Coding Harness

Model- and harness-agnostic agentic coding configuration—custom subagents, the
`custom-agent-plan` planning/review skill, technical role-boundary enforcement,
and helper scripts—compiled deterministically from a single canonical source
(`src/`) into **three** native harness formats:

1. **OpenCode V2 (`.opencode/`)** — first-class support for **Google Gemini**
   (`gemini-api` via Google AI Studio / Gemini API, `gemini-vertex` via Vertex AI
   ADC / Workload Identity Federation) as well as a `model-agnostic` profile that
   inherits whichever model is selected in OpenCode.
2. **Google Antigravity (`.agents/`)** — native `.agents/` bundle for the
   `agy` CLI, Antigravity 2.0, and Antigravity IDE (`antigravity-gemini` tiering
   or `antigravity-inherit`), with a `PreToolUse` protojson boundary hook.
3. **Claude Code (`.claude/`)** — full backward compatibility with Anthropic's
   Claude Code CLI and `anthropics/claude-code-action@v1`.

Host repositories mount whichever target they use (or multiple) as a standard git
submodule from the automated `dist/opencode`, `dist/antigravity`, or
`dist/claude` distribution branches—no build step required in consuming repos.

## Architecture & Layout

```text
src/
├── harness.json                         # Model tiers, profiles, colors, shell rules, path classes
├── agents/*.md                          # Vendor-neutral agent prompts + capability frontmatter
├── skills/custom-agent-plan/SKILL.md    # Canonical workflow with {{> partial}} slots
├── partials/{claude,opencode,antigravity}/*.md  # Runtime-specific blocks (worktrees, subagent dispatch, CI)
└── runtime/
    ├── claude/enforce-agent-boundaries.sh           # Claude PreToolUse jq hook
    ├── antigravity/enforce-agent-boundaries.py      # Antigravity PreToolUse protojson hook
    └── opencode/
        ├── enforce-boundaries/{index,evaluator}.ts  # OpenCode V2 @opencode/plugin
        └── subagent-sidebar/{index,model,tui}.tsx   # OpenCode TUI subagent sidebar plugin
scripts/
├── build-harness.py                     # Deterministic compiler (Python 3 stdlib only, zero pip deps)
├── build_antigravity.py                 # Antigravity (.agents/) target emitter
├── check-prompt-invariants.sh           # Multi-target prompt invariant & cross-target leak checker
├── prompt-ab-test.sh                    # Multi-runner (--runner opencode|antigravity|claude) A/B suite
├── prompt-ab-antigravity.py             # Antigravity stream-json runner & normalizer
├── tick-progress.sh                     # Shared runtime script (copied into all dist targets)
├── issue-meta.sh                        # Shared runtime script (Issue Types, native fields, sub-issues)
├── pr-new-comments.sh                   # Shared runtime script (GET-only human PR comment pre-post check)
├── delete-pushed-branch.sh              # Shared runtime script (safe local worktree branch cleanup)
└── lib-gh-helpers.sh                    # Shared runtime helper library
dist/                                    # Gitignored locally; published by CI to dist/* branches
├── claude/                              # Symlinked at ./.claude for local testing
├── opencode/                            # Symlinked at ./.opencode for local testing
└── antigravity/                         # Symlinked at ./.agents for local testing
```

### Model Tiers & Profiles (`src/harness.json`)

Agents declare an abstract `tier` (`reasoning`, `coding`, `fast`, or `writing`) rather than
hardcoding vendor model IDs:

| Tier | Agents | `gemini-api` (OpenCode) | `gemini-vertex` (Vertex AI) | `antigravity-gemini` (`agy`) | `claude-anthropic` (Claude) |
|---|---|---|---|---|---|
| `reasoning` | `project-orchestrator`, `code-reviewer` | `google/gemini-4-carbon#high` | `google-vertex/gemini-4-carbon#high` | `pro` (`effort: high`) | `opus` (`effort: high`) |
| `coding` | `senior-engineer` | `google/gemini-4-neon#low` | `google-vertex/gemini-4-neon#low` | `pro` (`effort: low`) | `sonnet` (`effort: low`) |
| `fast` | `junior-engineer`, `web-researcher` | `google/gemini-4-hydrogen#low` | `google-vertex/gemini-4-hydrogen#low` | `flash` (`effort: low`) | `haiku` (`effort: low`) |
| `writing` | `technical-writer` | `google/gemini-4-hydrogen#high` | `google-vertex/gemini-4-hydrogen#high` | `flash` (`effort: high`) | `haiku` (`effort: high`) |

`gemini-api` sets the default OpenCode session model (`default_model`) to
`google/gemini-4-carbon`, and `gemini-vertex` sets it to
`google-vertex/gemini-4-carbon`. Passing `--opencode-profile model-agnostic` to `scripts/build-harness.py` omits
per-agent `model` assignments in `opencode.jsonc` so every subagent inherits the
active OpenCode session model (`/models` or `opencode run --model ...`). This profile
makes the OpenCode distribution completely model-agnostic and provider-neutral.

## Agent role boundaries

The file- and tool-scope rules stated in `src/agents/*.md` (`project-orchestrator`
never reads or writes source directly, `technical-writer` only touches docs,
`senior-engineer` never touches docs/plans, `junior-engineer` and `code-reviewer`
are strictly read-only, `web-researcher` has zero repo/shell access) are enforced
technically in **both** targets from a single generated `boundaries.json`:

- **OpenCode V2 (`dist/opencode/`):** Enforced both declaratively via per-agent
  `permissions` (`read`, `edit`, `webfetch`, `websearch`, `subagent`, `shell`) +
  top-level `policies` (`tool.use` hard-denies) in `opencode.jsonc`, and
  dynamically via `plugins/enforce-boundaries/index.ts` (`ctx.permission.hook("evaluate")`
  and `ctx.tool.hook("execute.before")`), including shell-bypass guards and the
  `.opencode/worktrees/` primary-session coordinator guard.
- **Google Antigravity (`dist/antigravity/`):** Enforced via declarative
  `tools:` in `agents/*.md` and the `PreToolUse` protojson hook
  `hooks/enforce-agent-boundaries.py` wired in `hooks.json` against
  `hooks/boundaries.json` (plus `settings.json` `command(...)` shell rules
  passable via `agy --settings .agents/settings.json`), including the
  `.agents/worktrees/` primary-session coordinator guard and PR progress-comment
  guard.
- **Claude Code (`dist/claude/`):** Enforced via `tools:` frontmatter and the
  `PreToolUse` hook `hooks/enforce-agent-boundaries.sh` reading
  `hooks/boundaries.json`, including the `.claude/worktrees/` root-session
  coordinator guard.

Scope is matched on path shape at any depth: `docs/` and `plans/` match nested
subdirectories (`services/api/docs/`), and `README.md`, `AGENTS.md`, and
`CLAUDE.md` match at any depth (`plans/README.md` belongs to `plans/`, not
`docs/`). Scratch files under `/tmp` (or `$TMPDIR`) are exempt from in-repo
source restrictions so staging `gh ... --body-file` payloads works cleanly.

## Adding this repo as a submodule

CI publishes root-flattened compiled trees to `dist/opencode`,
`dist/antigravity`, and `dist/claude` on every push to `main`.

### For Antigravity projects

```bash
git submodule add -b dist/antigravity https://github.com/solwarsop/agentic-coding-harness.git .agents
git commit -m "Add agentic-coding-harness as .agents submodule"
```

Antigravity automatically discovers `.agents/agents/`, `.agents/skills/`, and
`.agents/hooks.json`. For CLI sessions using the harness shell allow/deny
rules, pass `agy --settings .agents/settings.json`.

### For OpenCode + Gemini projects

```bash
git submodule add -b dist/opencode https://github.com/solwarsop/agentic-coding-harness.git .opencode
git commit -m "Add agentic-coding-harness as .opencode submodule"
```

OpenCode automatically discovers `.opencode/opencode.jsonc`,
`.opencode/agents/`, `.opencode/skills/`, and `.opencode/plugins/`. Worktrees
created via `tools.opencode.worktree_create` are placed under
`.opencode/worktrees/<name>`, so `../../scripts/<script>` resolves identically to
Claude Code.

The OpenCode distribution also bundles the `subagent-sidebar` TUI plugin
(`plugins/subagent-sidebar`), which adds an interactive hierarchy of active
subagents, status indicators, token counts, and cost metrics to the OpenCode
TUI sidebar. Host projects can toggle or disable this plugin in their
`opencode.jsonc` by adding `"-subagent-sidebar"` (or `"-./plugins/subagent-sidebar"`)
to their `plugins` list.

### For Claude Code projects

```bash
git submodule add -b dist/claude https://github.com/solwarsop/agentic-coding-harness.git .claude
git commit -m "Add agentic-coding-harness as .claude submodule"
```

### Cloning & updating a host repo

Clone with submodules:

```bash
git clone --recurse-submodules <main-repo-url>
# or after cloning:
git submodule update --init --recursive
```

Pull the latest published target branch into a host repo (for `.opencode` or
`.claude`):

```bash
git submodule update --remote .opencode
git add .opencode
git commit -m "Update .opencode submodule"
```

## Developing & building locally

Edit files in `src/` and `scripts/`, then compile all targets into `dist/`
(symlinked locally by `.opencode -> dist/opencode`, `.agents -> dist/antigravity`,
and `.claude -> dist/claude`):

```bash
python3 scripts/build-harness.py
# Or select explicit OpenCode / Antigravity profiles:
python3 scripts/build-harness.py --opencode-profile gemini-vertex
python3 scripts/build-harness.py --opencode-profile model-agnostic
python3 scripts/build-harness.py --antigravity-profile antigravity-inherit

# Verify dist/ is up to date, check prompt invariants, and run unit tests:
python3 scripts/build-harness.py --check
bash scripts/check-prompt-invariants.sh
bash tests/pr-new-comments.test.sh
bash tests/delete-pushed-branch.test.sh
bash tests/tick-progress.test.sh
bash tests/enforce-boundaries.test.sh
bash tests/subagent-sidebar.test.sh
```

## Multi-runner A/B prompt testing (`scripts/prompt-ab-test.sh`)

After editing `src/agents/`, `src/skills/`, or `src/partials/`, run the
8-case behavioural suite under OpenCode (Gemini), Antigravity (`agy` + Gemini),
or Claude Code:

```bash
scripts/prompt-ab-test.sh list

# Run all 8 cases on OpenCode + Gemini (default profile: gemini-api):
scripts/prompt-ab-test.sh run --runner opencode --before WORKTREE --after WORKTREE --runs 3

# Run all 8 cases on Antigravity + Gemini:
scripts/prompt-ab-test.sh run --runner antigravity --before WORKTREE --after WORKTREE --runs 3

# Compare current OpenCode + Gemini directly against pre-migration Claude baseline:
scripts/prompt-ab-test.sh run \
  --before origin/main --before-runner claude \
  --after WORKTREE --after-runner opencode \
  --runs 3

# Rebuild the report from saved scores:
scripts/prompt-ab-test.sh report \
  --before origin/main --before-runner claude \
  --after WORKTREE --after-runner opencode
```

Runs are resumable (`score.json` files with a matching `case_hash` are skipped),
pause cleanly with exit code `3` on Gemini (`RESOURCE_EXHAUSTED` / `429`) or
Claude usage limits, normalize transcripts from both harnesses into
`raw/tool-calls.jsonl` and `raw/session.json`, and isolate GitHub calls offline
via `tests/prompt-ab/gh-stub/gh`. See `docs/github-action.md` for running either
target in GitHub Actions.
