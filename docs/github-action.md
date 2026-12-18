# Running the Harness in GitHub Actions (OpenCode + Gemini & Claude Code)

Workflow setup for running the custom-agent-plan CI mode in GitHub Actions under OpenCode with Gemini and under Claude Code, including helper script paths and submodule build steps.

## Contents

- Helper script paths
- Submodule layouts & CI build step
- 1. OpenCode V2 + Google Gemini (`.opencode` submodule or `agentic-coding-harness/`)
  - Starting sessions
  - Option A: Gemini Developer API (`GEMINI_API_KEY`, default `gemini-api` profile)
  - Option B: Keyless Vertex AI via Workload Identity Federation (`gemini-vertex` profile)
  - Option C: Provider-Agnostic Execution (`model-agnostic` profile)
- 2. Claude Code GitHub Action (`.claude` submodule or `agentic-coding-harness/`)
  - Starting sessions
  - Workflow configuration (apply manually; Claude cannot edit `.github/workflows`)

The `custom-agent-plan` skill has a CI mode compiled individually for each target (`dist/opencode/skills/custom-agent-plan/SKILL.md` and `dist/claude/skills/custom-agent-plan/SKILL.md`). Each mention (`@agent` for OpenCode or `@claude` for Claude Code) or `workflow_dispatch` run executes as a single ephemeral job; state lives in the PR thread via `**🤖 Agent — <Kind>**` signed comments, so the skill re-derives its phase on every run. The phase is read with `pr-new-comments.sh --anchor`, which reports the newest signed comment from a trusted author (a bot, or an OWNER, MEMBER or COLLABORATOR) as `anchor=`, the newest Progress comment as `progress=`, and any human replies posted after the anchor as item lines. Signed comments from other authors are ignored.

## Helper script paths

In CI, worktrees are skipped because the runner itself is disposable. Helper scripts (`tick-progress.sh`, `issue-meta.sh`, `pr-new-comments.sh`) run from the project root via `.opencode/scripts/<script>` (OpenCode) or `.claude/scripts/<script>` (Claude Code). Every script requires `jq` on `PATH` (pre-installed on GitHub-hosted `ubuntu-latest` runners).

## Submodule layouts & CI build step

- **Prebuilt target submodule (`.opencode` from `dist/opencode` or `.claude` from `dist/claude`):** Compiled artifacts are committed on the branch; `actions/checkout@v4` with `submodules: true` is sufficient.
- **Single-submodule dual-harness mount (`agentic-coding-harness/` + per-entry `.claude/*` and `.opencode/*` symlinks):** Because `agentic-coding-harness/dist/` is gitignored, the committed `.claude/*` and `.opencode/*` symlinks dangle on fresh CI checkouts until `dist/` is compiled. Add a build step immediately after checkout (and after `gh pr checkout` when switching to a PR branch):

```yaml
      - name: Build harness targets
        run: python3 agentic-coding-harness/scripts/build-harness.py
```

Pass `--target` (`opencode` or `claude`) or `--opencode-profile` (`gemini-vertex` or `model-agnostic`) to match your host repo's configuration. `build-harness.py` uses Python 3 stdlib only (no dependencies to install).

---

## 1. OpenCode V2 + Google Gemini (`.opencode` submodule or `agentic-coding-harness/`)

Mount the `dist/opencode` branch at `.opencode` (or mount `agentic-coding-harness/` with per-entry `.opencode/*` symlinks and the CI build step above) in your host repository (checked out with `submodules: true`):

```bash
git submodule add -b dist/opencode https://github.com/solwarsop/agentic-coding-harness.git .opencode
```

### Starting sessions

- Open an issue containing `@agent` and the task (`issues: [opened]`).
- Comment `@agent ...` on an issue or PR (`issue_comment` / `pull_request_review` / `pull_request_review_comment`).
- Run manually via `workflow_dispatch` with a `prompt` input.

Every approval or decision gate ends the job; reply with an `@agent` comment **on the PR** to continue.

`opencode run` starts the `liaison` primary agent by default (`default_agent` in the distributed `opencode.jsonc`). The `@custom-agent-plan` prefix in the commands below still asks it to use the skill for code-changing requests.

### Option A: Gemini Developer API (`GEMINI_API_KEY`, default `gemini-api` profile)

```yaml
name: OpenCode Gemini Agent

on:
  workflow_dispatch:
    inputs:
      prompt:
        description: Task for OpenCode
        required: true
  issue_comment:
    types: [created]
  pull_request_review_comment:
    types: [created]
  pull_request_review:
    types: [submitted]
  issues:
    types: [opened]

jobs:
  agent:
    if: |
      github.event_name == 'workflow_dispatch' ||
      (github.event_name == 'issue_comment' && contains(github.event.comment.body, '@agent')) ||
      (github.event_name == 'pull_request_review_comment' && contains(github.event.comment.body, '@agent')) ||
      (github.event_name == 'pull_request_review' && contains(github.event.review.body, '@agent')) ||
      (github.event_name == 'issues' && (contains(github.event.issue.body, '@agent') || contains(github.event.issue.title, '@agent')))
    runs-on: ubuntu-latest
    permissions:
      contents: write
      pull-requests: write
      issues: write
      actions: read
    steps:
      - name: Checkout repository (with .opencode submodule)
        uses: actions/checkout@v4
        with:
          submodules: true
          fetch-depth: 0

      - name: Check out PR branch when triggered on an existing PR
        if: github.event.issue.pull_request != null || github.event.pull_request != null
        env:
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
        run: |
          PR_NUM="${{ github.event.issue.number || github.event.pull_request.number }}"
          gh pr checkout "$PR_NUM"

      # Required when using the agentic-coding-harness/ submodule + per-entry symlink layout:
      # - name: Build harness targets
      #   run: python3 agentic-coding-harness/scripts/build-harness.py --target opencode

      - name: Install OpenCode V2 CLI
        run: npm install --global @opencode/cli

      - name: Run OpenCode with Gemini
        env:
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
          GEMINI_API_KEY: ${{ secrets.GEMINI_API_KEY }}
          GITHUB_ACTIONS: "true"
        run: |
          git config user.name "github-actions[bot]"
          git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
          PROMPT="${{ github.event.inputs.prompt || github.event.comment.body || github.event.review.body || github.event.issue.body }}"
          opencode run --standalone --auto --archived \
            "@custom-agent-plan Use the custom-agent-plan skill for requests that change code; answer questions and reviews directly without opening a PR. Request: ${PROMPT}"
```

### Option B: Keyless Vertex AI via Workload Identity Federation (`gemini-vertex` profile)

For enterprise Google Cloud setups without static API keys, authenticate with `google-github-actions/auth@v2` and compile (or override in project `opencode.jsonc`) with `--opencode-profile gemini-vertex`:

```yaml
    permissions:
      contents: write
      pull-requests: write
      issues: write
      id-token: write
      actions: read
    steps:
      - uses: actions/checkout@v4
        with:
          submodules: true
          fetch-depth: 0

      # Required when using the agentic-coding-harness/ submodule + per-entry symlink layout:
      # - name: Build harness targets
      #   run: python3 agentic-coding-harness/scripts/build-harness.py --target opencode --opencode-profile gemini-vertex

      - name: Authenticate to Google Cloud (Vertex AI ADC)
        uses: google-github-actions/auth@v2
        with:
          workload_identity_provider: ${{ vars.GCP_WORKLOAD_IDENTITY_PROVIDER }}
          service_account: ${{ vars.GCP_SERVICE_ACCOUNT }}

      - name: Install OpenCode V2 CLI
        run: npm install --global @opencode/cli

      - name: Run OpenCode on Vertex AI Gemini
        env:
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
          GOOGLE_CLOUD_PROJECT: ${{ vars.GOOGLE_CLOUD_PROJECT }}
          GOOGLE_VERTEX_LOCATION: ${{ vars.GOOGLE_VERTEX_LOCATION || 'us-central1' }}
          GITHUB_ACTIONS: "true"
        run: |
          PROMPT="${{ github.event.inputs.prompt || github.event.comment.body || github.event.review.body || github.event.issue.body }}"
          opencode run --standalone --auto --archived \
            --model google-vertex/gemini-4-carbon#high \
            "@custom-agent-plan Use the custom-agent-plan skill for requests that change code; answer questions and reviews directly. Request: ${PROMPT}"
```

### Option C: Provider-Agnostic Execution (`model-agnostic` profile)

When using OpenCode with models from other providers (Anthropic, OpenAI, local Ollama, etc.) or when you want all subagents to inherit the session model selected at runtime, build `.opencode` using `--opencode-profile model-agnostic`:

```bash
python3 agentic-coding-harness/scripts/build-harness.py --opencode-profile model-agnostic
```

(In the `agentic-coding-harness/` submodule layout, run that command in your CI build step before `opencode run`.) In the resulting `opencode.jsonc`, per-agent `model` assignments are omitted. In CI, pass `--model <provider>/<model>` directly to `opencode run`:

```yaml
      - name: Run OpenCode with Custom / Inherited Model
        env:
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
          ANTHROPIC_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}
          GITHUB_ACTIONS: "true"
        run: |
          PROMPT="${{ github.event.inputs.prompt || github.event.comment.body || github.event.review.body || github.event.issue.body }}"
          opencode run --standalone --auto --archived \
            --model anthropic/claude-sonnet-4-preview \
            "@custom-agent-plan Use the custom-agent-plan skill for requests that change code; answer questions and reviews directly. Request: ${PROMPT}"
```

---

## 2. Claude Code GitHub Action (`.claude` submodule or `agentic-coding-harness/`)

Mount the `dist/claude` branch at `.claude` (or mount `agentic-coding-harness/` with per-entry `.claude/*` symlinks and the CI build step above) in your host repository:

```bash
git submodule add -b dist/claude https://github.com/solwarsop/agentic-coding-harness.git .claude
```

### Starting sessions

- Open an issue containing `@claude` and the task (`issues: [opened]`).
- Comment `@claude ...` on an issue or PR.
- Run manually (`workflow_dispatch`) with a `prompt` input.

Every approval or decision gate ends the job; reply with an `@claude` comment **on the PR** to continue.

### Workflow configuration (apply manually; Claude cannot edit `.github/workflows`)

```yaml
on:
  workflow_dispatch:
    inputs:
      prompt:
        description: Task for Claude
        required: true
  # ...existing @claude triggers...

permissions:
  contents: write
  pull-requests: write
  issues: write
  id-token: write
  actions: read

steps:
  - uses: actions/checkout@v4
    with:
      submodules: true

  # Required when using the agentic-coding-harness/ submodule + per-entry symlink layout:
  # - name: Build harness targets
  #   run: python3 agentic-coding-harness/scripts/build-harness.py --target claude

  - uses: anthropics/claude-code-action@v1
    with:
      claude_code_oauth_token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
      prompt: ${{ github.event.inputs.prompt }}   # only set for workflow_dispatch
      settings: ./.claude/settings.json           # permissions + PreToolUse boundary hook
      claude_args: |
        --append-system-prompt "Use the 'custom-agent-plan' skill (.claude/skills/custom-agent-plan/SKILL.md) for requests that change code. Answer questions and reviews directly. In CI the tracking comment holds one line and nothing else: the outcome plus a link to the signed comment. It has no checklist, no todo list, no restated summary and no restated 'not done' list. The signed comments are the only record. This overrides the action prompt's todo-list and final-summary instructions."
        --allowedTools "Bash(gh pr *),Bash(gh issue *),Bash(gh label create*),Bash(.claude/scripts/*),Bash(git *)"
```

The `Bash(.claude/scripts/*)` allow entry covers every helper script, including `pr-new-comments.sh` (the CI pre-post comment check).
