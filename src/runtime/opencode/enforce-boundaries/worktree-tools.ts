import type { BoundariesConfig } from "./evaluator.js"

// Built-in worktree/session-move tools reach the plugin either directly or as
// nested calls from `execute` Code Mode, named like `opencode_worktree_create`.
const WORKTREE_TOOL_RE = /worktree_create|worktree_remove|session[._]move/

export function isWorktreeToolName(name: string): boolean {
  return WORKTREE_TOOL_RE.test(name)
}

export function executeCodeTouchesWorktree(code: string): boolean {
  return WORKTREE_TOOL_RE.test(code)
}

export function isPrimaryAgent(b: BoundariesConfig, agent: string): boolean {
  return (b.primary_agents ?? []).includes(agent)
}

// Only primary agents (the liaison, a hidden build) manage worktrees; every
// other agent, ruled or not, is denied the tools and `execute` code touching them.
export function worktreeToolDenial(
  b: BoundariesConfig,
  agent: string | undefined,
  tool: string,
  input: Record<string, unknown>,
): string | undefined {
  if (!agent || isPrimaryAgent(b, agent)) return undefined
  const code =
    typeof input.code === "string" ? input.code : JSON.stringify(input ?? {})
  if (
    isWorktreeToolName(tool) ||
    (tool === "execute" && executeCodeTouchesWorktree(code))
  ) {
    return `${agent} must not create, remove or move worktrees — the liaison manages the worktree.`
  }
  return undefined
}
