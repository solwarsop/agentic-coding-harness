import { Plugin } from "@opencode/plugin"
import {
  evaluateBoundary,
  loadBoundaries,
  prunedToolsForAgent,
} from "./evaluator"
import { worktreeToolDenial } from "./worktree-tools"

const SKILL_ID = "custom-agent-plan"

export default Plugin.define({
  id: "enforce-boundaries",
  async setup(ctx) {
    const boundaries = loadBoundaries()

    // Sessions that loaded the custom-agent-plan skill; a cwd inside a task
    // worktree also counts as active (covers user-invoked skills).
    const skillSessions = new Set<string>()
    const skillActive = (sessionID: string | undefined, cwd: string): boolean =>
      (sessionID !== undefined && skillSessions.has(sessionID)) ||
      `${cwd.replace(/\/+$/, "")}/`.includes(boundaries.worktree_marker)

    await ctx.session.hook("context", (event) => {
      const sessionID = (event as { sessionID?: string }).sessionID
      const toRemove = prunedToolsForAgent(
        boundaries,
        event.agent,
        Object.keys(event.tools),
        sessionID !== undefined && skillSessions.has(sessionID),
      )
      for (const toolName of toRemove) {
        delete event.tools[toolName]
      }
    })

    const resolveSessionCwd = async (sessionID: string): Promise<string> => {
      try {
        const session = (await ctx.session.get({ sessionID })) as {
          directory?: string
        }
        if (session?.directory) return session.directory
      } catch {
        // Fall back to plugin location directory if session lookup is unavailable.
      }
      return ctx.location.directory
    }

    await ctx.permission.hook("evaluate", async (event) => {
      const cwd = await resolveSessionCwd(event.sessionID)
      const resources = event.resources.length > 0 ? event.resources : [""]
      const active = skillActive(event.sessionID, cwd)

      for (const res of resources) {
        const query =
          event.action === "shell"
            ? { agent: event.agent, cwd, action: "shell", command: res }
            : event.action === "subagent"
              ? {
                  agent: event.agent,
                  cwd,
                  action: "subagent",
                  targetSubagent: res,
                }
              : event.action === "glob" || event.action === "grep"
                ? { agent: event.agent, cwd, action: "search", pattern: res }
                : { agent: event.agent, cwd, action: event.action, path: res }

        const decision = evaluateBoundary(boundaries, {
          ...query,
          skillActive: active,
        })
        if (!decision.allowed) {
          event.effect = "deny"
          event.message = decision.reason ?? "Blocked by agent boundary policy."
          return
        }
      }
    })

    await ctx.tool.hook("execute.before", async (event) => {
      const cwd = await resolveSessionCwd(event.sessionID)
      const input = (event.input ?? {}) as Record<string, unknown>

      if (event.tool === "skill") {
        const id = typeof input.id === "string" ? input.id : input.name
        if (typeof id === "string" && id.includes(SKILL_ID)) {
          skillSessions.add(event.sessionID)
        }
      }
      const active = skillActive(event.sessionID, cwd)

      const worktreeDeny = worktreeToolDenial(
        boundaries,
        event.agent,
        event.tool,
        input,
      )
      if (worktreeDeny) throw new Error(worktreeDeny)

      let decision = { allowed: true } as { allowed: boolean; reason?: string }
      if (event.tool === "read") {
        decision = evaluateBoundary(boundaries, {
          agent: event.agent,
          skillActive: active,
          cwd,
          action: "read",
          path: typeof input.path === "string" ? input.path : "",
        })
      } else if (
        event.tool === "edit" ||
        event.tool === "write" ||
        event.tool === "patch"
      ) {
        const paths: string[] = []
        if (typeof input.path === "string") paths.push(input.path)
        if (typeof input.filePath === "string") paths.push(input.filePath)
        for (const p of paths) {
          decision = evaluateBoundary(boundaries, {
            agent: event.agent,
            skillActive: active,
            cwd,
            action: "write",
            path: p,
          })
          if (!decision.allowed) break
        }
      } else if (event.tool === "grep" || event.tool === "glob") {
        decision = evaluateBoundary(boundaries, {
          agent: event.agent,
          skillActive: active,
          cwd,
          action: "search",
          path: typeof input.path === "string" ? input.path : "",
          pattern:
            typeof input.include === "string"
              ? input.include
              : typeof input.pattern === "string" && event.tool === "glob"
                ? input.pattern
                : "",
        })
      } else if (event.tool === "shell") {
        const shellCwd =
          typeof input.workdir === "string" && input.workdir
            ? input.workdir
            : cwd
        decision = evaluateBoundary(boundaries, {
          agent: event.agent,
          skillActive: active,
          cwd: shellCwd,
          action: "shell",
          command: typeof input.command === "string" ? input.command : "",
        })
      } else if (event.tool === "webfetch" || event.tool === "websearch") {
        decision = evaluateBoundary(boundaries, {
          agent: event.agent,
          skillActive: active,
          cwd,
          action: "web",
        })
      } else if (event.tool === "subagent") {
        decision = evaluateBoundary(boundaries, {
          agent: event.agent,
          skillActive: active,
          cwd,
          action: "subagent",
          targetSubagent: typeof input.agent === "string" ? input.agent : "",
        })
      }

      if (!decision.allowed) {
        throw new Error(decision.reason ?? "Blocked by agent boundary policy.")
      }
    })
  },
})
