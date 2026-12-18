# Dual-Target Model-Agnostic Harness Plan (`src/` → Claude Code & OpenCode / Gemini)

Plan to compile one canonical, model-agnostic src/ definition into both Claude Code (.claude) and OpenCode/Gemini (.opencode) harness targets, with shared boundaries, model profiles, dist branches and a dual-runner A/B suite.

## Contents

- Goal
- High-Level Architecture
- Current Coupling Inventory (Why Compilation Is Needed)
- Canonical Source Design (`src/`)
  - 1. Repository Layout on `main`
  - 2. Canonical Manifest (`src/harness.json`)
  - 3. Canonical Agent Frontmatter (`src/agents/<name>.md`)
  - 4. Template Tokens & Named Partials
- Compiler Translation Matrix (`scripts/build-harness.py`)
- Distribution & Submodule Consumption Model
  - Primary Distribution: Automated Target Branches (`dist/claude` & `dist/opencode`)
  - Local Development Inside This Repository
- Phased Implementation Roadmap
  - Phase 1: Canonical Manifest & Build Script Foundation
  - Phase 2: Decouple Signatures, Prompts & Partials (`src/agents/`, `src/skills/`, `src/partials/`)
  - Phase 3: Shared `boundaries.json` & Dual Runtime Adapters
  - Phase 4: OpenCode V2 + Gemini Configuration (`opencode.jsonc`)
  - Phase 5: Multi-Target Prompt Invariant Checker (`scripts/check-prompt-invariants.sh`)
  - Phase 6: Dual-Runner A/B Evaluation Suite (`scripts/prompt-ab-test.sh` & `tests/prompt-ab/`)
  - Phase 7: CI Workflows, Distribution Branches & Documentation
- Gemini-on-OpenCode Operational Notes
- Verification Checklist

## Goal

Refactor `agentic-coding-harness` around a **canonical, model- and harness-agnostic source interface (`src/`)** that compiles via a deterministic build script into **both** native harness formats:

1. **OpenCode V2 target (`.opencode/` format)** — first-class support for **Google Gemini models** (`google/*` via Gemini Developer API and `google-vertex/*` via Vertex AI ADC/OIDC), as well as any other OpenCode provider profile.
2. **Claude Code target (`.claude/` format)** — full backward compatibility with Anthropic's Claude Code CLI and `claude-code-action`.

By generating both targets from one canonical definition:
- Prompts, role boundaries, review routing, issue classification, and helper scripts never drift between harnesses.
- Vendor/model specifics (Anthropic `opus`/`sonnet`/`haiku` vs. Gemini Pro/Flash `#variant` IDs) live strictly in **model profiles** inside configuration, never in prompt prose.
- `scripts/prompt-ab-test.sh` can benchmark prompt revisions—and compare **Gemini on OpenCode** directly against **Claude on Claude Code**—on the exact same test cases.

---

## High-Level Architecture

```text
Canonical Source (src/ + scripts/)
├── src/harness.json                 # Abstract tiers, provider profiles, shell rules, path classes, agent scopes
├── src/agents/*.md                  # Vendor-neutral agent prompts + generic capability frontmatter
├── src/skills/custom-agent-plan/    # Shared 90% workflow + {{> partial}} slots for runtime-specific sections
├── src/partials/{claude,opencode}/  # Target-specific blocks (worktrees, subagent dispatch, CI mode)
├── src/runtime/{claude,opencode}/   # Thin boundary-enforcement adapters consuming generated boundaries.json
└── scripts/*.sh                     # Shared runtime helpers (tick-progress, issue-meta, pr-new-comments, etc.)
              │
              ▼  scripts/build-harness.py [--opencode-profile gemini-api|gemini-vertex|...]
     ┌────────┴────────┐
     ▼                 ▼
dist/claude/      dist/opencode/
(.claude layout)  (.opencode layout)
```

Inside this repository, `.claude/` and `.opencode/` are real directories of relative per-entry symlinks into `dist/claude/` and `dist/opencode/`, which let maintainers test both harnesses side by side locally. For consuming repositories, CI publishes root-flattened `dist/claude` and `dist/opencode` branches so host projects mount whichever target (or both) they use via standard `git submodule add`.

---

## Current Coupling Inventory (Why Compilation Is Needed)

| Area | Current Claude Coupling | Canonicalization Strategy |
|---|---|---|
| **1. Submodule mount & discovery** | Assumes `.claude/`. OpenCode discovers `.claude/skills` and `CLAUDE.md` as fallbacks, **not** `.claude/agents/`, `.claude/settings.json`, or `.claude/hooks/`. | Compile two complete directory trees (`dist/claude` and `dist/opencode`) published to `dist/claude` and `dist/opencode` branches. |
| **2. Helper script relative paths** | Hardcodes `.claude/scripts/<script>` and `../../scripts/<script>` (assuming `.claude/worktrees/<name>`). | Substitute `{{HARNESS_DIR}}` (`.claude` vs `.opencode`); set `worktree.directory: ".opencode/worktrees"` in `opencode.jsonc` so `../../scripts/<script>` resolves identically in both harnesses. |
| **3. Model names & effort tiers** | Frontmatter hardcodes `model: opus\|sonnet\|haiku` and `effort: high\|low`; `project-orchestrator.md` names `Opus`/`Sonnet`/`Haiku` in prose. | Declare `tier: reasoning \| coding \| fast` in canonical frontmatter; map tiers via named profiles in `src/harness.json` (`claude-default`, `gemini-api`, `gemini-vertex`). |
| **4. Agent schema, tool names & nesting** | Frontmatter uses Claude `tools:` lists and named colours (`pink`, `blue`); omits OpenCode's `mode: subagent` and hex `color`. OpenCode defaults `experimental.subagent_depth` to `1`, blocking `project-orchestrator` from spawning depth-2 subagents. | Compiler emits Claude `tools:`/`model:`/`effort:` for `dist/claude` and V2 `mode: subagent`, hex `color`, per-agent `permissions`, and `experimental.subagent_depth: 2` for `dist/opencode`. |
| **5. Permissions & boundary hook** | `settings.json` uses `Bash(...)` allow/deny + `PreToolUse` bash hook (`enforce-agent-boundaries.sh` parsing Claude stdin JSON). | Generate `settings.json` (Claude) and ordered V2 `permissions` + hard-deny `policies` in `opencode.jsonc` (OpenCode), plus a shared `boundaries.json` consumed by thin Claude Bash and OpenCode TypeScript plugin adapters. |
| **6. Worktree & subagent mechanics** | `SKILL.md` encodes Claude `EnterWorktree`/`ExitWorktree` workarounds, `ScheduleWakeup`, and `.claude/agent-memory`. OpenCode uses `worktree_create` + `session.move` (at safe step boundaries) and always-async background `subagent` calls. | Extract `{{> worktree-convention}}`, `{{> subagent-dispatch}}`, and `{{> ci-mode}}` into `src/partials/{claude,opencode}/`. |
| **7. Project instructions filename** | Prompts and boundary checks hardcode `CLAUDE.md`. OpenCode uses `AGENTS.md` (with `CLAUDE.md` fallback). | Substitute `{{INSTRUCTIONS_FILE}}` (`CLAUDE.md` in Claude target; `AGENTS.md` with `CLAUDE.md` fallback note in OpenCode target) and classify both filenames as orchestrator-owned plan/instruction files in `boundaries.json`. |
| **8. PR comment signatures & parser** | `SKILL.md` signs comments `**🤖 Claude — <Kind>**`, and `scripts/pr-new-comments.sh` (lines 53, 57) hardcodes `startswith("**🤖 Claude —")` in `jq`. | Switch canonical signature to `**🤖 Agent — <Kind>**`; update `pr-new-comments.sh` to match **both** `**🤖 Agent —` and legacy `**🤖 Claude —` so existing PRs stay resumable. |
| **9. CI & A/B test runner** | `.github/workflows/claude.yml` assumes `claude-code-action`; `scripts/prompt-ab-test.sh` and `tests/prompt-ab/lib.sh` parse `claude -p --output-format stream-json`. | Provide CI templates for both harnesses; add `--runner opencode\|claude` adapter to `prompt-ab-test.sh` normalizing transcripts into a harness-neutral JSONL format. |

---

## Canonical Source Design (`src/`)

### 1. Repository Layout on `main`

```text
agentic-coding-harness/
├── src/
│   ├── harness.json                         # Single source of truth for tiers, profiles, permissions & scopes
│   ├── agents/
│   │   ├── project-orchestrator.md
│   │   ├── senior-engineer.md
│   │   ├── junior-engineer.md
│   │   ├── code-reviewer.md
│   │   ├── technical-writer.md
│   │   └── web-researcher.md
│   ├── skills/
│   │   └── custom-agent-plan/
│   │       └── SKILL.md
│   ├── partials/
│   │   ├── claude/
│   │   │   ├── worktree-convention.md
│   │   │   ├── ci-mode.md
│   │   │   └── subagent-dispatch.md
│   │   └── opencode/
│   │       ├── worktree-convention.md
│   │       ├── ci-mode.md
│   │       └── subagent-dispatch.md
│   └── runtime/
│       ├── claude/
│       │   └── enforce-agent-boundaries.sh  # Reads generated hooks/boundaries.json
│       └── opencode/
│           └── enforce-boundaries/
│               └── index.ts                 # V2 @opencode/plugin reading generated boundaries.json
├── scripts/
│   ├── build-harness.py                     # Deterministic compiler (Python 3 stdlib only, zero pip deps)
│   ├── link-harness.py                      # Host-repo builder & per-entry .claude/.opencode symlink installer
│   ├── check-prompt-invariants.sh           # Validates src/ and compiled dist/{claude,opencode}
│   ├── prompt-ab-test.sh                    # Dual-runner (--runner opencode|claude) A/B evaluation suite
│   ├── tick-progress.sh                     # Shared runtime script (copied into both dist targets)
│   ├── issue-meta.sh                        # Shared runtime script
│   ├── pr-new-comments.sh                   # Shared runtime script
│   ├── delete-pushed-branch.sh              # Shared runtime script
│   └── lib-gh-helpers.sh                    # Shared runtime helper library
├── dist/                                    # Gitignored locally (or CI-verified); linked per entry from .claude/ & .opencode/
│   ├── claude/
│   └── opencode/
├── .claude/                                 # Per-entry symlinks to ../dist/claude/<entry>; worktrees/ gitignored
├── .opencode/                               # Per-entry symlinks to ../dist/opencode/<entry>; worktrees/ gitignored
├── docs/
├── plans/
└── tests/
```

### 2. Canonical Manifest (`src/harness.json`)

`src/harness.json` holds every structured setting that differs in syntax across harnesses:

1. **Abstract Model Tiers & Provider Profiles**
   - Tiers: `reasoning` (orchestrator & code reviewer), `coding` (senior engineer), `fast` (junior engineer, technical writer, web researcher).
   - Profiles:
     - `claude-anthropic` (for `dist/claude`): maps `reasoning → { model: "opus", effort: "high" }`, `coding → { model: "sonnet", effort: "low" }`, `fast → { model: "haiku", effort: "low" }` (with optional per-agent effort omission such as `technical-writer`).
     - `gemini-api` (default for `dist/opencode` using Google AI Studio / Gemini API): maps tiers to `google/<gemini-pro>#high`, `google/<gemini-pro-or-flash>#low`, `google/<gemini-flash>#low`, plus optional `providers.google.models.<id>.variants` definitions so `#high` / `#low` reasoning variants always resolve cleanly in OpenCode V2.
     - `gemini-vertex` (for Vertex AI): same tier mapping under `google-vertex/<model>#<variant>`.
     - `model-agnostic` (optional OpenCode profile): omits `agents.<id>.model` in `opencode.jsonc` so all subagents inherit whichever model the user selected in OpenCode (`/models` or `opencode run --model ...`).

2. **Color Palette**
   - Maps canonical color names to 6-digit hex codes for OpenCode V2:
     `pink: "#ec4899"`, `blue: "#3b82f6"`, `cyan: "#06b6d4"`, `orange: "#f97316"`, `green: "#22c55e"`.

3. **Path Classifications (shared by compiler & `boundaries.json`)**
   - `doc_paths`: `docs/**` at any depth (`docs/*`, `*/docs/*`), `README.md` at any depth (`README.md`, `*/README.md`), excluding anything under `plans/`.
   - `plan_paths`: `plans/**` at any depth (`plans/*`, `*/plans/*`), plus `AGENTS.md` and `CLAUDE.md` at any depth.
   - `scratch_paths`: `/tmp/**` (and `$TMPDIR` runtime allowance).

4. **Global Shell Allow / Deny Lists**
   - Declared once as canonical command prefix/wildcard patterns:
     - `allow`: `git status*`, `git diff*`, `git log*`, `git branch --show-current*`, `git checkout*`, `git switch*`, `git add*`, `git commit*`, `git fetch*`, `git push*`, `gh pr create --draft*`, `gh pr comment*`, `gh pr view*`, `gh pr list*`, `gh issue *`, `gh label create*`, `../../scripts/<script> *`, `{{HARNESS_DIR}}/scripts/<script> *`, `git worktree remove*`, `ruff*`, `pytest*`, `pyright*`, `python*`.
     - `deny` (hard-denied): force pushes, remote branch deletes, `git reset --hard*`, `git clean*`, `git branch -D*`, `git worktree remove*--f*`, `git worktree remove* -f*`, `gh pr merge*`, `gh pr ready*`, `gh repo delete*`, mutating raw `gh api` calls, `rm -rf*`, `rm -fr*`, destructive `gcloud` commands.

### 3. Canonical Agent Frontmatter (`src/agents/<name>.md`)

Each file in `src/agents/*.md` uses vendor-neutral frontmatter describing **what the agent is allowed to do**, not how a specific CLI encodes tools:

```yaml
---
name: "project-orchestrator"
description: "Use this agent to consult, update, or verify the long-term project plan..."
tier: reasoning
color: pink
capabilities:
  read: ["markdown", "docs", "plans"]   # "all" | "none" | subset of path classes
  write: ["plans"]                      # "code" | "docs" | "plans" | "none"
  shell: "standard"                     # "standard" | "readonly" | "none"
  web: false                            # true | false
  subagents: ["junior-engineer", "web-researcher", "senior-engineer", "code-reviewer", "technical-writer"]
  claude_extra_tools: ["ListMcpResourcesTool", "ReadMcpResourceTool", "EnterWorktree", "ExitWorktree", "Skill"]
---
```

### 4. Template Tokens & Named Partials

To avoid turning Markdown prompts into a complex templating language, `scripts/build-harness.py` supports **only two minimal constructs**:

1. **Inline tokens** (exact string replacement):
   - `{{HARNESS_DIR}}` → `.claude` (Claude target) or `.opencode` (OpenCode target).
   - `{{INSTRUCTIONS_FILE}}` → `CLAUDE.md` (Claude target) or `AGENTS.md` (OpenCode target, with one parenthetical fallback note `"AGENTS.md (or CLAUDE.md if absent)"` where host repos are read).
   - `{{CI_TRIGGER}}` → `@claude` (Claude target) or `@agent` (OpenCode target).

2. **Named partial includes** (`{{> partial-name}}` on its own line), resolved from `src/partials/<target>/<partial-name>.md`:
   - `{{> worktree-convention}}` — in `SKILL.md`:
     - *Claude partial:* `EnterWorktree` / `ExitWorktree` lifecycle, false-alarm unmerged-commit fallback, `.claude/agent-memory` cleanup.
     - *OpenCode partial:* `tools.opencode.worktree_create` + `tools.opencode.session.move` (noting `session.move` applies at the next safe step boundary, so destination commands run in the following step) + verified `tools.opencode.worktree_remove({ directory, force: false })` and `.opencode/scripts/delete-pushed-branch.sh`.
   - `{{> ci-mode}}` — in `SKILL.md`:
     - *Claude partial:* `anthropics/claude-code-action` branch reuse (`claude/issue-N-*`) and single-line tracking-comment override.
     - *OpenCode partial:* `opencode run --standalone --auto --archived` ephemeral runner flow (normal `<prefix>/<slug>` branch creation on Phase 0 or PR branch checkout on resume; no tracking-comment workaround needed).
   - `{{> subagent-dispatch}}` — in `project-orchestrator.md`:
     - *Claude partial:* concise dispatch note for `Agent` tool calls.
     - *OpenCode partial:* explicit note that `subagent` calls run asynchronously in the background (launch parallel `junior-engineer` and `web-researcher` calls in one turn, then end the turn or await `<background-result kind="subagent">` notifications without polling).

---

## Compiler Translation Matrix (`scripts/build-harness.py`)

| Canonical Concept | Compiled Claude Target (`dist/claude/`) | Compiled OpenCode V2 Target (`dist/opencode/`) |
|---|---|---|
| **Root config file** | `settings.json` (`autoMemoryEnabled: false`, `hooks.PreToolUse`, `permissions.allow` / `permissions.deny`) | `opencode.jsonc` (`$schema`, `experimental.subagent_depth: 2`, `worktree.directory: ".opencode/worktrees"`, `default_agent: "liaison"`, ordered `permissions` (ending with `subagent` denies for `general`/`explore`), `policies`, `plugins`, `agents.<id>.model`, built-ins `plan`/`general`/`explore` disabled and `build` hidden) |
| **Shell permission order** | Separate `allow: ["Bash(...)"]` and `deny: ["Bash(...)"]` arrays | Single ordered `permissions` array (last match wins): `{ action: "shell", resource: "*", effect: "ask" }` → `allow` rules → `deny` rules, **plus** top-level `policies` (`tool.use` on `shell:...`) so interactive "Allow always" never overrides hard denies |
| **Agent frontmatter** | `name`, `description`, `tools: ...`, `model: opus\|sonnet\|haiku`, `effort: high\|low`, `color: pink` | `name`, `description`, `mode: subagent` (`mode: primary` for the OpenCode-only `liaison`, from the optional canonical `targets`/`mode`/`skill_scoped` keys), `color: "#ec4899"`, `permissions: [...]` (with `model` emitted in `opencode.jsonc` under `agents.<id>.model` from the active profile) |
| **Per-agent file & tool scope** | Enforced via `tools:` frontmatter + `hooks/enforce-agent-boundaries.sh` reading `hooks/boundaries.json` | Enforced **both** declaratively via V2 `agents.<id>.permissions` (`read`, `edit`, `webfetch`, `websearch`, `subagent`, `shell`) **and** dynamically via `plugins/enforce-boundaries/index.ts` reading `plugins/enforce-boundaries/boundaries.json` |
| **Worktree guard (fail-closed)** | `enforce-agent-boundaries.sh` denies source edits by the root session (the liaison) and by any subagent without a boundaries rule when `cwd` is under `/.claude/worktrees/` (exempting `/tmp`) | `plugins/enforce-boundaries/index.ts` denies source edits by any agent without an active boundaries rule when the active directory is under `/.opencode/worktrees/` (exempting `/tmp` / `$TMPDIR`), and denies worktree create/remove/session-move tools to every non-primary agent |
| **Shared runtime scripts** | Copied to `dist/claude/scripts/*.sh` (`chmod +x`) | Copied to `dist/opencode/scripts/*.sh` (`chmod +x`) |

---

## Distribution & Submodule Consumption Model

Host repositories can either mount a prebuilt target branch directly at `.claude` or `.opencode` without running a build step of their own, or mount `main` once at `agentic-coding-harness/` and link per-entry symlinks with `scripts/link-harness.py`.

### Primary Distribution: Automated Target Branches (`dist/claude` & `dist/opencode`)
A GitHub Actions workflow (`.github/workflows/build-dist.yml`) runs `python3 scripts/build-harness.py` on every push to `main`, verifies invariants, and force-publishes the root-flattened contents of `dist/claude/` and `dist/opencode/` (each including a generated `.gitignore` for `worktrees/`, `*.local.*`, `agent-memory/`, `*.lock`, and `.DS_Store`) to two dedicated branches:

- **For OpenCode + Gemini repositories:**
  ```bash
  git submodule add -b dist/opencode https://github.com/solwarsop/agentic-coding-harness.git .opencode
  ```
- **For Claude Code repositories:**
  ```bash
  git submodule add -b dist/claude https://github.com/solwarsop/agentic-coding-harness.git .claude
  ```
- **For repositories using both (or custom OpenCode profiles):** Either add both prebuilt submodules above, or mount `main` once at `agentic-coding-harness/` and run `python3 agentic-coding-harness/scripts/link-harness.py`:
  ```bash
  git submodule add https://github.com/solwarsop/agentic-coding-harness.git agentic-coding-harness
  python3 agentic-coding-harness/scripts/link-harness.py
  ```
  `scripts/link-harness.py` builds `agentic-coding-harness/dist/{claude,opencode}` (forwarding `--target`, `--claude-profile`, and `--opencode-profile`), creates real `.claude/` and `.opencode/` directories populated with relative per-entry symlinks (`../agentic-coding-harness/dist/<target>/<entry>`, skipping dotfiles such as `.gitignore`), migrates legacy single-directory symlinks in place with fail-closed live-worktree and collision guards, and leaves `.claude/worktrees/` and `.opencode/worktrees/` as real host-repo directories (with CI running `python3 agentic-coding-harness/scripts/build-harness.py` after checkout). Existing `.claude` consumers can also switch their `.gitmodules` branch to `dist/claude` seamlessly.

### Local Development Inside This Repository
- `dist/` is gitignored on `main` and generated locally via `scripts/build-harness.py`.
- `.claude/` and `.opencode/` are real directories holding one relative symlink per harness entry (`../dist/<target>/<entry>`), with real gitignored `worktrees/` directories so rebuilds never delete live worktrees. They allow immediate local testing with both `claude` and `opencode` CLIs against uncommitted working-tree edits; `tests/harness-layout.test.sh` guards the layout.

---

## Phased Implementation Roadmap

### Phase 1: Canonical Manifest & Build Script Foundation
1. Create `src/harness.json` capturing the current global shell allow/deny rules, color map, path classes (`docs`, `plans`, `scratch`), agent capability declarations, and three initial model profiles (`claude-anthropic`, `gemini-api`, `gemini-vertex`).
2. Write `scripts/build-harness.py` (Python 3 standard library only: `json`, `pathlib`, `re`, `shutil`, `argparse`) supporting:
   - `scripts/build-harness.py` (builds both `dist/claude` and `dist/opencode`).
   - `--opencode-profile <name>` (defaults to `gemini-api`; supports `gemini-vertex` and `model-agnostic`).
   - `--check` (builds into a temp dir and exits non-zero if a target dir is missing or invalid).
3. Link `.claude/` and `.opencode/` into `dist/claude` and `dist/opencode` as real directories of per-entry symlinks (adding `dist/` to `.gitignore`).

### Phase 2: Decouple Signatures, Prompts & Partials (`src/agents/`, `src/skills/`, `src/partials/`)
1. **PR comment signature migration:**
   - Update `scripts/pr-new-comments.sh` (lines 53, 57) to treat both `**🤖 Agent —` and legacy `**🤖 Claude —` as signed agent comments.
   - Add regression tests in `tests/pr-new-comments.test.sh` verifying cutoff calculation and filtering for both prefixes and mixed threads.
2. **Extract canonical agents (`src/agents/*.md`):**
   - Move `agents/*.md` to `src/agents/*.md` with canonical capability frontmatter.
   - Remove Anthropic model names from `project-orchestrator.md` (`Opus`/`Sonnet`/`Haiku` table column → role/scope descriptions; `"You run on Opus"` → `"Never read source, notebooks or test files yourself"`).
   - Replace hardcoded `.claude/...` and `CLAUDE.md` strings with `{{HARNESS_DIR}}` and `{{INSTRUCTIONS_FILE}}` (noting `CLAUDE.md` fallback where appropriate), and lowercase/generalize tool references (`webfetch`/`websearch`, `edit`/`write`).
   - Add the raw-Markdown output rule (*"Output raw Markdown headings directly — do not wrap your response in an outer Markdown code fence"*) to `project-orchestrator.md`, `code-reviewer.md`, and `technical-writer.md` so Gemini models never fence structured templates.
3. **Extract canonical skill & partials (`src/skills/custom-agent-plan/SKILL.md` + `src/partials/`):**
   - Switch signatures in `SKILL.md` to `**🤖 Agent — <Kind>**` and generalize the Phase 0 branch prefix rule (*"no harness/model prefix such as `claude/`, `opencode/`, or `gemini/`"*).
   - Extract `worktree-convention.md`, `ci-mode.md`, and `subagent-dispatch.md` into `src/partials/claude/` and `src/partials/opencode/`.

### Phase 3: Shared `boundaries.json` & Dual Runtime Adapters
1. Have `scripts/build-harness.py` emit a normalized `boundaries.json` into both `dist/claude/hooks/boundaries.json` and `dist/opencode/plugins/enforce-boundaries/boundaries.json` directly from `src/harness.json` + `src/agents/*.md` frontmatter.
2. Refactor `src/runtime/claude/enforce-agent-boundaries.sh` to read agent scopes and path rules from `boundaries.json` via `jq` (preserving identical exit-code `2` denials and `permissionDecision: allow` behaviour for Claude Code).
3. Implement `src/runtime/opencode/enforce-boundaries/index.ts` using OpenCode V2's `Plugin.define` (`@opencode/plugin`):
   - Hook `ctx.permission.hook("evaluate", ...)` and `ctx.tool.hook("execute.before", ...)` against `boundaries.json` to enforce:
     - The worktree coordinator rule (denying primary-agent source edits inside `/.opencode/worktrees/` while allowing `/tmp` and `$TMPDIR` scratch files).
     - Shell bypass guards (preventing `project-orchestrator` from reading source files via `shell` and preventing `code-reviewer` / `junior-engineer` / `technical-writer` from mutating out-of-scope files via `shell`).
4. Add a unit test (`tests/enforce-boundaries.test.sh`) feeding synthetic tool-call payloads to the Claude hook and testing the OpenCode permission/plugin rule evaluator against the same fixture cases.

### Phase 4: OpenCode V2 + Gemini Configuration (`opencode.jsonc`)
1. Implement the OpenCode V2 config emitter in `scripts/build-harness.py` producing `dist/opencode/opencode.jsonc`:
   - `"$schema": "https://opencode.ai/config.json"`
   - `"experimental": { "subagent_depth": 2 }`
   - `"worktree": { "directory": ".opencode/worktrees" }`
   - `"plugins": [{ "package": "./.opencode/plugins/enforce-boundaries" }]` (adjusted to OpenCode's project-root resolution path)
   - Ordered `permissions` (`shell` `ask` → allowed commands → denied commands; `external_directory`/`read`/`edit` `allow` for `/tmp/*`) + hard-deny `policies`.
   - `agents.<id>` entries merging model assignments from the selected Gemini profile (`gemini-api` or `gemini-vertex`) and declarative per-agent `permissions`.
2. Validate locally with `opencode debug config` and `opencode debug agents`.

### Phase 5: Multi-Target Prompt Invariant Checker (`scripts/check-prompt-invariants.sh`)
1. Update `scripts/check-prompt-invariants.sh` to run `scripts/build-harness.py` first, then validate:
   - **Shared invariants** across both `dist/claude` and `dist/opencode` (`**🤖 Agent — ...**` signatures, output templates, fail-closed issue classification strings, do-not-use routing clauses, zero raw `{{...}}` unexpanded placeholders).
   - **Target-specific invariants**:
     - `dist/claude`: Claude frontmatter keys (`tools`, `model`, `effort`, named `color`), `.claude/scripts/<script>`, `EnterWorktree`/`ExitWorktree`.
     - `dist/opencode`: OpenCode V2 frontmatter keys (`mode: subagent`, hex `color: "#..."`, zero V1/Claude `tools:` or `opus`/`sonnet`/`haiku` leaks), `.opencode/scripts/<script>`, OpenCode worktree lifecycle, `AGENTS.md` primary references.

### Phase 6: Dual-Runner A/B Evaluation Suite (`scripts/prompt-ab-test.sh` & `tests/prompt-ab/`)
1. Add `--runner opencode|claude` (and `--model` / `--profile`) to `scripts/prompt-ab-test.sh`:
   - Compile the requested git ref (if `src/` exists at that ref; otherwise fall back to raw legacy `.claude` tree so historical refs like pre-migration `origin/main` still work as `--before`!) into the scratch fixture's `.opencode/` or `.claude/` directory.
   - **OpenCode runner adapter:** invokes `opencode run --standalone --auto --archived --format json` (temporarily setting `mode: all` on the target subagent in single-agent test cases so `opencode run --agent <id>` can invoke it directly), captures final output to `raw/result.txt`, and normalizes tool calls into `raw/tool-calls.jsonl` (`{ name, input, is_subagent }` using canonical lowercase names: `read`, `grep`, `glob`, `edit`, `write`, `shell`, `subagent`, `webfetch`, `websearch`).
   - **Claude runner adapter:** wraps existing `claude -p --output-format stream-json` execution and maps its PascalCase `tool_use` events (`Read` → `read`, `Agent`/`Task` → `subagent` with normalized `input.agent`, `file_path` → `path`) into the same `raw/tool-calls.jsonl` format.
   - Extend `pause_re` rate-limit detection to cover Google/Gemini quota responses (`RESOURCE_EXHAUSTED`, `rateLimitExceeded`, `quota exceeded`, `429`) so resumable runs (`exit 3`) work reliably with Gemini quotas.
2. Update `tests/prompt-ab/lib.sh` and `tests/prompt-ab/cases/*/check.sh` to query `raw/tool-calls.jsonl` and check `🤖 Agent — ...` signatures.
3. Run the 8-case suite on Gemini via `--runner opencode` and compare pass rates against `--runner claude`.

### Phase 7: CI Workflows, Distribution Branches & Documentation
1. Add `.github/workflows/build-dist.yml`:
   - On PRs: run `scripts/build-harness.py`, `scripts/check-prompt-invariants.sh`, and `tests/*.test.sh`.
   - On push to `main`: publish compiled `dist/claude/` and `dist/opencode/` trees to the `dist/claude` and `dist/opencode` branches.
2. Update `docs/github-action.md` (or split into `docs/ci-opencode-gemini.md` and `docs/ci-claude-action.md`) covering:
   - Running the harness in GitHub Actions with **OpenCode + Gemini** (both `GEMINI_API_KEY` and keyless Vertex AI Workload Identity Federation via `google-github-actions/auth@v2`).
   - Running the harness with `anthropics/claude-code-action@v1`.
3. Update `README.md` to document the canonical `src/` workflow, `scripts/build-harness.py`, Gemini model profiles, and the `-b dist/opencode` / `-b dist/claude` submodule commands.

---

## Gemini-on-OpenCode Operational Notes

1. **Preventing Outer Markdown Fence Wrapping:** Gemini models sometimes wrap template responses in ```` ```markdown ... ``` ````. Phase 2 adds an explicit raw-Markdown instruction to `project-orchestrator`, `code-reviewer`, and `technical-writer`, which Phase 6 verifies via `check.sh` heading anchors (`^## ...`).
2. **Reasoning Variants (`#high` / `#low`):** OpenCode V2 errors if a model selector names an undefined `#variant`. The `gemini-api` and `gemini-vertex` profiles in `src/harness.json` will explicitly declare or verify `high` and `low` variants under `providers.<id>.models.<model>.variants` in `opencode.jsonc` when needed.
3. **Implicit Prefix Caching & Timeouts:** Gemini caches prompt prefixes automatically without Anthropic `cache_control` markers, and OpenCode V2 defaults Gemini `headerTimeout` to 10 minutes (vs. 5 minutes for other providers), suiting long `project-orchestrator` and `code-reviewer` reasoning passes out of the box.

---

## Verification Checklist

- [x] `python3 scripts/build-harness.py` deterministically produces `dist/claude/` and `dist/opencode/` with zero external dependencies.
- [x] `scripts/check-prompt-invariants.sh` passes on both compiled targets with no unexpanded `{{...}}` tokens or cross-target leaks.
- [x] `tests/pr-new-comments.test.sh`, `tests/delete-pushed-branch.test.sh`, and `tests/enforce-boundaries.test.sh` all pass.
- [x] `opencode debug config` and `opencode debug agents` load `dist/opencode/` cleanly with zero V1 deprecation warnings.
- [x] `scripts/prompt-ab-test.sh run --runner opencode --runs 3` passes all 8 behavioural cases using Gemini models, with no regressions relative to the Claude baseline (`--before origin/main --runner claude`).
