# Sol's Agentic Coding Harness

Model- and harness-agnostic agentic coding configuration—custom subagents, the
`custom-agent-plan` planning/review skill, technical role-boundary enforcement,
and helper scripts—compiled deterministically from a single canonical source
(`src/`) into **both** native harness formats:

1. **OpenCode V2 (`.opencode/`)** — first-class support for **Google Gemini**
   (`gemini-api` via Google AI Studio / Gemini API, `gemini-vertex` via Vertex AI
   ADC / Workload Identity Federation) as well as a `model-agnostic` profile that
   inherits whichever model is selected in OpenCode.
2. **Claude Code (`.claude/`)** — full backward compatibility with Anthropic's
   Claude Code CLI and `anthropics/claude-code-action@v1`.

Host repositories mount whichever target they use (or both) as a standard git
submodule from the automated `dist/opencode` or `dist/claude` distribution
branches—no build step required in consuming repos.

## Architecture & Layout

```text
src/
├── harness.json                         # Model tiers, profiles, colors, shell rules, path classes
├── agents/*.md                          # Vendor-neutral agent prompts + capability frontmatter
├── skills/custom-agent-plan/SKILL.md    # Canonical workflow with {{> partial}} slots
├── partials/{claude,opencode}/*.md      # Runtime-specific blocks (worktrees, subagent dispatch, CI)
└── runtime/
    ├── claude/enforce-agent-boundaries.sh       # Claude PreToolUse jq hook
    └── opencode/
        ├── enforce-boundaries/{index,evaluator}.ts  # OpenCode V2 @opencode/plugin
        └── subagent-sidebar/{index,model,tui}.tsx   # OpenCode TUI subagent sidebar plugin
scripts/
├── build-harness.py                     # Deterministic compiler (Python 3 stdlib only, zero pip deps)
├── check-prompt-invariants.sh           # Multi-target prompt invariant & cross-target leak checker
├── prompt-ab-test.sh                    # Dual-runner (--runner opencode|claude) A/B evaluation suite
├── tick-progress.sh                     # Shared runtime script (copied into both dist targets)
├── issue-meta.sh                        # Shared runtime script (Issue Types, native fields, sub-issues)
├── pr-new-comments.sh                   # Shared runtime script (GET-only human PR comment pre-post check)
├── delete-pushed-branch.sh              # Shared runtime script (safe local worktree branch cleanup)
└── lib-gh-helpers.sh                    # Shared runtime helper library
dist/                                    # Gitignored locally; published by CI to dist/* branches
├── claude/                              # Linked from ./.claude/<entry> for local testing
└── opencode/                            # Linked per entry from ./.opencode/<entry> for local testing
```

### Model Tiers & Profiles (`src/harness.json`)

Agents declare an abstract `tier` (`reasoning`, `coding`, `fast`, or `writing`) rather than
hardcoding vendor model IDs:

| Tier | Agents | `gemini-api` (default OpenCode) | `gemini-vertex` (Vertex AI) | `claude-anthropic` (Claude) |
|---|---|---|---|---|
| `reasoning` | `project-orchestrator`, `code-reviewer` | `google/gemini-4-carbon#high` | `google-vertex/gemini-4-carbon#high` | `opus` (`effort: high`) |
| `coding` | `senior-engineer` | `google/gemini-4-neon#low` | `google-vertex/gemini-4-neon#low` | `sonnet` (`effort: low`) |
| `fast` | `junior-engineer`, `web-researcher` | `google/gemini-4-hydrogen#low` | `google-vertex/gemini-4-hydrogen#low` | `haiku` (`effort: low`) |
| `writing` | `technical-writer` | `google/gemini-4-hydrogen#high` | `google-vertex/gemini-4-hydrogen#high` | `haiku` (`effort: high`) |
| `liaison` | `liaison` (OpenCode primary agent) | `google/gemini-4-neon#low` | `google-vertex/gemini-4-neon#low` | `sonnet` (`effort: low`), unused: Claude Code has no `liaison` agent yet |

`gemini-api` sets the default OpenCode session model (`default_model`) to
`google/gemini-4-carbon`, and `gemini-vertex` sets it to
`google-vertex/gemini-4-carbon`. Passing `--opencode-profile model-agnostic` to `scripts/build-harness.py` omits
per-agent `model` assignments in `opencode.jsonc` so every agent, `liaison` included, inherits the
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
  and `ctx.tool.hook("execute.before")`), including shell-bypass guards, the
  fail-closed worktree guard for `.opencode/worktrees/` (a subagent without a
  boundaries rule cannot edit source there), and a block on worktree
  create/remove/session-move tools for every subagent.
- **Claude Code (`dist/claude/`):** Enforced via `tools:` frontmatter and the
  `PreToolUse` hook `hooks/enforce-agent-boundaries.sh` reading
  `hooks/boundaries.json`, including the fail-closed worktree guard for
  `.claude/worktrees/`: the liaison (the main session) and any subagent without a
  boundaries rule (`general-purpose`, `Explore`, etc.) cannot write source inside
  a worktree.

Scope is matched on path shape at any depth: `docs/` and `plans/` match nested
subdirectories (`services/api/docs/`), and `README.md`, `AGENTS.md`, and
`CLAUDE.md` match at any depth (`plans/README.md` belongs to `plans/`, not
`docs/`). Scratch files under `/tmp` (or `$TMPDIR`) are exempt from in-repo
source restrictions so staging `gh ... --body-file` payloads works cleanly.

Local runs of `custom-agent-plan` keep each worktree on a throwaway branch
(`worktree-<name>` under Claude Code) that the worktree tool creates, so the
task branch is never held by a worktree and you can `git switch` to it in your
main checkout. Pushes from a worktree name the task branch explicitly, as
`git push origin HEAD:<branch>`, rather than a bare `git push`.

The liaison boundary is not hook-enforced on Claude Code. The host session
running `custom-agent-plan` is the **liaison** (the `liaison` primary agent on
OpenCode, the main session on Claude Code). It owns PR comments, gates,
Progress, worktree, branch and PR mechanics, and the dispatch loop. The
`project-orchestrator` owns diagnosis, planning, verification and judgement.
On Claude Code this split is prompt-level only, since the hook cannot tell a
dispatch from a diagnosis. On OpenCode the liaison's no-code-read limits are
enforced by the plugin only while the skill is active; outside the skill the
liaison is a normal assistant with its full tool set.

## Adding this repo as a submodule

CI publishes root-flattened compiled trees to `dist/opencode` and `dist/claude`
on every push to `main`.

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

The distributed `opencode.jsonc` sets `default_agent` to `liaison`, so a plain
OpenCode session opens in the liaison. The built-in `plan`, `general` and
`explore` agents are disabled and `build` is hidden. Spawning `general` and
`explore` subagents is denied.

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

Edit files in `src/` and `scripts/`, then compile both targets into `dist/`
(linked locally by the per-entry symlinks in `.claude/` and `.opencode/`; see
"Working on this repo itself"):

```bash
python3 scripts/build-harness.py
# Or select an explicit OpenCode profile:
python3 scripts/build-harness.py --opencode-profile gemini-vertex
python3 scripts/build-harness.py --opencode-profile model-agnostic

# Verify dist/ is up to date, check prompt invariants, and run unit tests:
python3 scripts/build-harness.py --check
bash scripts/check-prompt-invariants.sh
bash tests/pr-new-comments.test.sh
bash tests/delete-pushed-branch.test.sh
bash tests/harness-layout.test.sh
bash tests/enforce-boundaries.test.sh
bash tests/subagent-sidebar.test.sh
bash tests/tick-progress.test.sh
```

## Working on this repo itself

`.claude/` and `.opencode/` here are real directories, each holding one relative
symlink per entry the harness reads. `.claude/` has `agents`, `skills`, `hooks`,
`scripts` and `settings.json`; `.opencode/` has `agents`, `plugins`, `scripts`,
`skills` and `opencode.jsonc`. Each points to `../dist/<target>/<entry>`. Neither
is a single directory link (`.claude -> dist/claude`), because Claude Code
refuses `EnterWorktree` when `.claude`, `.claude/worktrees` or
`.claude/worktrees/<name>` is a symlink, and `.opencode` mirrors that layout.
Worktrees land in `.claude/worktrees/` and `.opencode/worktrees/`, which are
gitignored. The links dangle until `dist/` exists, so run
`python3 scripts/build-harness.py` after cloning and after editing `src/`.

If the build output gains an entry Claude Code or OpenCode reads, add a matching
relative `.claude/<entry>` or `.opencode/<entry>` symlink too.
`tests/harness-layout.test.sh` checks both layouts: each `dist/<target>/` entry
has a tracked symlink to `../dist/<target>/<entry>`, and neither directory is a
symlink or has tracked files under `worktrees/`.

Windows clones need `core.symlinks=true` (for example
`git clone -c core.symlinks=true <url>`), or the symlinks check out as plain
text files.

Existing clones from before this layout need a one-time migration:

1. Remove any active worktrees (`git worktree list`, then
   `git worktree remove <path>`) before pulling.
2. Pull, then run `git worktree prune`.
3. Delete the leftover gitignored `worktrees/` directory at the repo root,
   where old-layout worktrees lived.
4. Move any root `settings.local.json` into `.claude/`, since Claude Code now
   reads it from there.
5. Run `python3 scripts/build-harness.py` to create `dist/`.

Existing OpenCode clones, where `.opencode` was a single symlink to
`dist/opencode`, need a separate one-time migration. Worktrees created under the
old symlink physically live in `dist/opencode/worktrees`, and any rebuild deletes
them, so remove them first:

1. Remove any active OpenCode worktrees (`git worktree list`, then
   `git worktree remove <path>`) before pulling.
2. Pull, then run `git worktree prune`.
3. Run `python3 scripts/build-harness.py` to recreate `dist/` and the per-entry
   links in `.opencode/`.

## Dual-runner A/B prompt testing (`scripts/prompt-ab-test.sh`)

After editing `src/agents/`, `src/skills/`, or `src/partials/`, run the
8-case behavioural suite under OpenCode (Gemini), Claude Code, or directly
comparing Gemini on OpenCode against a Claude baseline:

```bash
scripts/prompt-ab-test.sh list

# Run all 8 cases on OpenCode + Gemini (default profile: gemini-api):
scripts/prompt-ab-test.sh run --runner opencode --before WORKTREE --after WORKTREE --runs 3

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
