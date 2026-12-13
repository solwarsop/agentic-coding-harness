# Antigravity Target Port (`src/` -> `.agents/` / `dist/antigravity/`)

## Goal

Compile the canonical `src/` harness into a third native target, **`dist/antigravity/`** (mounted by host repositories at **`.agents/`**), so Google Antigravity (`agy` CLI, Antigravity 2.0, and Antigravity IDE) runs with the same role boundaries, Gemini tiering, `custom-agent-plan` workflow, PR progress-guard, CI support, and A/B test coverage as OpenCode V2 + Gemini.

---

## Verified Antigravity Runtime Contracts

Verified directly against the installed `agy` CLI and Antigravity customization docs:

1. **Workspace Discovery Root (`.agents/`)**
   - Antigravity walks upward from CWD to the repo root discovering `.agents/` (`skills/<name>/SKILL.md`, `agents/<name>.md`, `hooks.json`, `plugins/<name>/`, `AGENTS.md`, `GEMINI.md`).
   - Compiled output lives at `dist/antigravity/` (published to the root-flattened `dist/antigravity` branch) and is symlinked locally at `.agents -> dist/antigravity`.
   - Template tokens for target `antigravity`:
     - `{{HARNESS_DIR}}` -> `.agents`
     - `{{INSTRUCTIONS_FILE}}` -> `AGENTS.md` (with `GEMINI.md` / `CLAUDE.md` fallback note where host repos are read)
     - `{{CI_TRIGGER}}` -> `@agent`

2. **Custom Agents (`.agents/agents/*.md`) & Declarative vs. Runtime Enforcement**
   - `agy --agent <name>` and `invoke_subagent(TypeName="<name>")` load `.agents/agents/<name>.md` YAML frontmatter (`name`, `description`, `model`, `effort`, `subagent`, `mainAgent`, `tools`).
   - Observed `init` telemetry from `agy --agent <name> --output-format stream-json` shows all built-in tools remain exposed in the session tool list even when `tools:` is listed in frontmatter. Declarative `tools:` is still emitted for IDE/docs clarity, while **`.agents/hooks.json` (`PreToolUse`) is the mandatory enforcement gate**.
   - Model identifiers observed via `agy models` / `agy`: `gemini-4-hydrogen-high`, `gemini-4-hydrogen-xhigh`, `gemini-4-hydrogen-medium`, `gemini-4-hydrogen-low`, plus tier aliases `pro` / `flash` / `flash_lite` / `inherit` (`model: flash` maps dynamically in subagents, e.g. `gemini-4-hydrogen-tiered-high`).

3. **`PreToolUse` Hook Contract (`.agents/hooks.json` -> `hooks/enforce-agent-boundaries.py`)**
   - **Fail-open behavior:** Workspace `PreToolUse` hooks in Antigravity fail open on non-zero exit codes or invalid JSON. Blocking a tool call requires exiting **`0`** and emitting strict camelCase protojson: `{"decision": "deny", "reason": "..."}` (or `{"decision": "allow"}`).
   - **Payload shape:** CamelCase JSON on `stdin` (`conversationId`, `rootConversationId`, `cwd`, `hookEventName`, `modelName`, `stepIdx`, `transcriptPath`, `workspacePaths`, `toolCall: { id, name, args }`).
   - **Tool names & arg keys handled:**
     - CLI: `read_file` / `edit_file` / `write_file` (`Path`), `run_command` (`CommandLine`), `invoke_subagent` (`TypeName`), `search_web` (`query`).
     - IDE aliases: `view_file` (`AbsolutePath`), `replace_file_content` / `multi_replace_file_content` / `write_to_file` (`TargetFile`), `list_dir` (`DirectoryPath`), `grep_search` / `find_by_name` (`SearchPath` / `SearchDirectory`).
   - **Agent identity resolution:**
     1. Primary: `ANTIGRAVITY_AGENT` environment variable (exported to hook processes).
     2. Fallback for nested subagents (`conversationId != rootConversationId` when `ANTIGRAVITY_AGENT` is unset): walk `<brain_root>/*/.system_generated/logs/transcript.jsonl` (derived from `transcriptPath`) to match `invoke_subagent` `args.TypeName` to the `conversationId` returned in the immediately following `GENERIC` step.

4. **Permissions (`settings.json`) & CLI Invocation**
   - `agy` loads global settings from `~/.gemini/antigravity-cli/settings.json` and accepts session-scoped overrides via `--settings <path>`.
   - Compiled `dist/antigravity/settings.json` emits `permissions: { allow: [...], ask: [...], deny: [...] }` using Antigravity's `command(...)` syntax (`Deny > Ask > Allow`).
   - Headless print mode requires `-p "<prompt>"` (or `-p="..."`) with the prompt attached directly to `-p`, and `--output-format stream-json` emits `init`, `step_update` (`tool`, `subagent`, `agent_response`), and `result` NDJSON events.

5. **Worktree Convention**
   - Each `run_command` starts in the workspace root (`cd` does not persist across calls), while `read_file` / `edit_file` / `write_file` accept absolute paths.
   - Tasks create a single disposable worktree under `.agents/worktrees/<slug>` via `git worktree add`, operate using `<worktree-dir>` paths and `git -C <worktree-dir>` (keeping `../../scripts/` or `.agents/scripts/` literal-prefix invocation), and clean up with `git worktree remove <worktree-dir>` (never `--force`) plus `.agents/scripts/delete-pushed-branch.sh <worktree-branch>`.

---

## Compiler & Runtime Layout

```text
src/
├── harness.json                                    # + antigravity-gemini, antigravity-inherit profiles
├── partials/antigravity/
│   ├── ci-mode.md
│   ├── subagent-dispatch.md
│   └── worktree-convention.md
└── runtime/antigravity/
    └── enforce-agent-boundaries.py                 # Stdlib-only PreToolUse protojson evaluator
scripts/
├── build_antigravity.py                            # Antigravity target emitter (imported by build-harness.py)
├── build-harness.py                                # + --target antigravity|all, --antigravity-profile
├── check-prompt-invariants.sh                      # Validates dist/{claude,opencode,antigravity}
├── prompt-ab-antigravity.py                        # agy -p stream-json runner + normalizer
└── prompt-ab-test.sh                               # + --runner antigravity, --antigravity-profile
```
