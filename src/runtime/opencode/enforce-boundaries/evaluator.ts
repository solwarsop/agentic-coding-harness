import { readFileSync } from "node:fs"
import { dirname, join } from "node:path"
import { fileURLToPath } from "node:url"

import { enforceProgressGuard } from "./progress-guard.js"
import { isPrimaryAgent, isWorktreeToolName } from "./worktree-tools.js"

export interface BoundariesConfig {
  harness_dir: string
  worktree_marker: string
  agent_memory_prefix: string
  path_classes: {
    docs: {
      directories: string[]
      basenames: string[]
      exclude_directories: string[]
    }
    plans: {
      directories: string[]
      basenames: string[]
    }
    markdown: {
      extensions: string[]
    }
    scratch: {
      prefixes: string[]
      include_tmpdir: boolean
    }
  }
  shell_guards: {
    mutating_substrings: string[]
    mutating_tokens: string[]
    source_read_commands: string[]
  }
  worktree_coordinator: {
    allow_write_classes: string[]
    deny_message: string
  }
  denied_subagents?: string[]
  primary_agents?: string[]
  agents: Record<
    string,
    {
      skill_scoped?: boolean
      read: "all" | "none" | string[]
      write: "none" | string[]
      write_outside_repo?: boolean
      shell: "standard" | "readonly" | "orchestrator" | "none"
      web: boolean
      subagents: string[]
      messages: Record<string, string>
    }
  >
}

export interface BoundaryQuery {
  agent?: string
  isPrimarySession?: boolean
  cwd: string
  action: string
  path?: string
  pattern?: string
  command?: string
  targetSubagent?: string
  skillActive?: boolean
  tmpdir?: string
  home?: string
}

export interface BoundaryResult {
  allowed: boolean
  reason?: string
}

export function loadBoundaries(customPath?: string): BoundariesConfig {
  const file =
    customPath ?? join(dirname(fileURLToPath(import.meta.url)), "boundaries.json")
  return JSON.parse(readFileSync(file, "utf8")) as BoundariesConfig
}

export function cleanPath(p: string): string {
  if (!p) return ""
  const s = p.replace(/\\/g, "/")
  const abs = s.startsWith("/")
  const out: string[] = []
  for (const seg of s.split("/")) {
    if (!seg || seg === ".") continue
    if (seg === "..") {
      if (out.length > 0 && out[out.length - 1] !== "..") {
        out.pop()
      } else if (!abs) {
        out.push("..")
      }
    } else {
      out.push(seg)
    }
  }
  return abs ? "/" + out.join("/") : out.join("/")
}

function resolveAbs(p: string, base: string): string {
  if (!p) return ""
  if (p.startsWith("/")) return cleanPath(p)
  if (base) return cleanPath(`${base}/${p}`)
  return cleanPath(p)
}

function underDir(p: string, d: string): boolean {
  return (
    p === d ||
    p.startsWith(`${d}/`) ||
    p.includes(`/${d}/`) ||
    p.endsWith(`/${d}`)
  )
}

function basenameIs(p: string, name: string): boolean {
  const parts = p.split("/")
  return (parts[parts.length - 1] ?? "") === name
}

export function createClassifier(b: BoundariesConfig) {
  const isPlan = (p: string): boolean =>
    Boolean(p) &&
    (b.path_classes.plans.directories.some((d) => underDir(p, d)) ||
      b.path_classes.plans.basenames.some((n) => basenameIs(p, n)))

  const isDoc = (p: string): boolean =>
    Boolean(p) &&
    !b.path_classes.docs.exclude_directories.some((d) => underDir(p, d)) &&
    (b.path_classes.docs.directories.some((d) => underDir(p, d)) ||
      b.path_classes.docs.basenames.some((n) => basenameIs(p, n)))

  const isMarkdown = (p: string): boolean =>
    Boolean(p) &&
    b.path_classes.markdown.extensions.some((ext) => p.endsWith(ext))

  const matchesClass = (p: string, cls: string): boolean => {
    if (cls === "plans") return isPlan(p)
    if (cls === "docs") return isDoc(p) && !isPlan(p)
    if (cls === "markdown") return isMarkdown(p)
    if (cls === "code") return !isDoc(p) && !isPlan(p)
    return false
  }

  return { isPlan, isDoc, isMarkdown, matchesClass }
}

function isMutatingShell(cmd: string, b: BoundariesConfig): boolean {
  if (!cmd) return false
  if (b.shell_guards.mutating_substrings.some((sub) => cmd.includes(sub))) {
    return true
  }
  if (cmd.includes("ruff") && cmd.includes("--fix")) {
    return true
  }
  for (const tok of b.shell_guards.mutating_tokens) {
    const re = new RegExp(`(^|[;&|({\`\\s])${tok}(\\s|$)`)
    if (re.test(cmd)) return true
  }
  const stripped = cmd
    .replace(/[0-9]*>&[0-9]+/g, "")
    .replace(/[0-9]*>+\s*\/dev\/null/g, "")
  if (/(^|[^>-])>+\s*[^\s&]/.test(stripped)) {
    return true
  }
  return false
}

function isOrchestratorShellViolation(
  cmd: string,
  b: BoundariesConfig,
  cls: ReturnType<typeof createClassifier>,
): boolean {
  if (!cmd) return false
  const gitShowMatches = [
    ...cmd.matchAll(/git\s+show\s+\S+:([^\s"']+)/g),
  ].map((m) => m[1] ?? "")
  if (
    gitShowMatches.some(
      (p) => p && !cls.isMarkdown(p) && !cls.isDoc(p) && !cls.isPlan(p),
    )
  ) {
    return true
  }
  if (
    cmd.includes("sed -i") ||
    cmd.includes("perl -i") ||
    (cmd.includes("ruff") && cmd.includes("--fix"))
  ) {
    return true
  }
  if (/cat\s*>+\s*(\/tmp\/|\/private\/tmp\/|"?\$TMPDIR)/.test(cmd)) {
    return false
  }
  const firstLine = cmd.split("\n")[0] ?? ""
  for (const rawSeg of firstLine.split(/[;&|]+/)) {
    const seg = rawSeg.trim()
    if (!seg) continue
    const toks = seg.split(/\s+/).filter(Boolean)
    if (toks.length <= 1) continue
    const bin = (toks[0] ?? "").split("/").pop() ?? ""
    if (!b.shell_guards.source_read_commands.includes(bin)) continue
    for (const rawArg of toks.slice(1)) {
      if (
        rawArg.startsWith("-") ||
        rawArg.startsWith(">") ||
        rawArg.startsWith("<") ||
        rawArg.startsWith("$")
      ) {
        continue
      }
      const arg = rawArg.replace(/^["']|["']$/g, "")
      if (!arg.includes("/") && !arg.includes(".")) continue
      if (
        arg.startsWith("/tmp/") ||
        arg.startsWith("/private/tmp/") ||
        arg.startsWith("/dev/")
      ) {
        continue
      }
      if (!cls.isMarkdown(arg) && !cls.isDoc(arg) && !cls.isPlan(arg)) {
        return true
      }
    }
  }
  return false
}

export function evaluateBoundary(
  b: BoundariesConfig,
  q: BoundaryQuery,
): BoundaryResult {
  const cls = createClassifier(b)
  const agent = q.agent ?? ""
  const normCwd = cleanPath(q.cwd).replace(/\/+$/, "")
  const rawPath = q.path ?? ""
  const absPath = resolveAbs(rawPath, normCwd)
  const normTmp = cleanPath(q.tmpdir ?? process.env.TMPDIR ?? "").replace(
    /\/+$/,
    "",
  )
  const normHome = cleanPath(q.home ?? process.env.HOME ?? "").replace(
    /\/+$/,
    "",
  )

  const tmpAllowed =
    b.path_classes.scratch.include_tmpdir &&
    Boolean(normTmp) &&
    (!normHome || !`${normHome}/`.startsWith(`${normTmp}/`))

  const isScratch =
    Boolean(absPath) &&
    (b.path_classes.scratch.prefixes.some((pre) => absPath.startsWith(pre)) ||
      (tmpAllowed &&
        (absPath.startsWith(`${normTmp}/`) ||
          absPath.startsWith(`/private${normTmp}/`) ||
          (normTmp.startsWith("/private/") &&
            absPath.startsWith(`${normTmp.replace(/^\/private/, "")}/`)))))

  const inRepo =
    Boolean(absPath) &&
    Boolean(normCwd) &&
    (absPath === normCwd || absPath.startsWith(`${normCwd}/`)) &&
    !isScratch

  const relPath = !rawPath
    ? ""
    : inRepo
      ? absPath === normCwd
        ? "."
        : absPath.slice(normCwd.length + 1)
      : cleanPath(rawPath)

  const isOwnMemory =
    Boolean(relPath) &&
    Boolean(agent) &&
    underDir(relPath, `${b.agent_memory_prefix}${agent}`)

  const normAction = normalizeAction(q.action)

  if (normAction === "shell") {
    const progressDeny = enforceProgressGuard(q)
    if (progressDeny && !progressDeny.allowed) return progressDeny
  }

  if (normAction === "write" && isOwnMemory) {
    return { allowed: true }
  }

  if (
    normAction === "subagent" &&
    q.targetSubagent &&
    (b.denied_subagents ?? []).includes(q.targetSubagent)
  ) {
    return {
      allowed: false,
      reason: `Subagent '${q.targetSubagent}' is disabled in this harness — dispatch junior-engineer or senior-engineer instead.`,
    }
  }

  // A skill-scoped agent's rule binds only while its skill is active.
  const agentRule = agent ? b.agents[agent] : undefined
  const rule =
    agentRule && (!agentRule.skill_scoped || q.skillActive) ? agentRule : undefined
  if (rule) {
    if (normAction === "read") {
      if (rule.read === "none") {
        return { allowed: false, reason: rule.messages.read }
      }
      if (Array.isArray(rule.read)) {
        if (
          isScratch ||
          !relPath ||
          rule.read.some((c) => cls.matchesClass(relPath, c))
        ) {
          return { allowed: true }
        }
        return { allowed: false, reason: rule.messages.read }
      }
      return { allowed: true }
    }

    if (normAction === "search") {
      if (rule.read === "none") {
        return { allowed: false, reason: rule.messages.read }
      }
      if (Array.isArray(rule.read)) {
        if (
          relPath &&
          relPath !== "." &&
          !isScratch &&
          !rule.read.some((c) => cls.matchesClass(relPath, c))
        ) {
          return { allowed: false, reason: rule.messages.read }
        }
        const pat = (q.pattern ?? "").trim()
        if (pat && /\.(py|ts|tsx|js|jsx|rs|go|java|c|cpp|rb|ipynb)\b/.test(pat)) {
          if (!cls.isDoc(pat) && !cls.isPlan(pat)) {
            return { allowed: false, reason: rule.messages.read }
          }
        }
      }
      return { allowed: true }
    }

    if (normAction === "write") {
      if (rule.write === "none") {
        return { allowed: false, reason: rule.messages.write }
      }
      if (Array.isArray(rule.write)) {
        if (!inRepo && rule.write_outside_repo === true) {
          return { allowed: true }
        }
        if (rule.write.some((c) => cls.matchesClass(relPath, c))) {
          return { allowed: true }
        }
        return { allowed: false, reason: rule.messages.write }
      }
      return { allowed: true }
    }

    if (normAction === "shell") {
      const cmd = q.command ?? ""
      if (rule.shell === "none") {
        return { allowed: false, reason: rule.messages.shell }
      }
      if (rule.shell === "readonly" && isMutatingShell(cmd, b)) {
        return { allowed: false, reason: rule.messages.shell }
      }
      if (
        rule.shell === "orchestrator" &&
        isOrchestratorShellViolation(cmd, b, cls)
      ) {
        return { allowed: false, reason: rule.messages.shell }
      }
      return { allowed: true }
    }

    if (normAction === "web") {
      if (!rule.web) {
        return {
          allowed: false,
          reason:
            rule.messages.web ??
            `${agent} does not have web access — dispatch web-researcher instead.`,
        }
      }
      return { allowed: true }
    }

    if (normAction === "subagent") {
      if (q.targetSubagent && !rule.subagents.includes(q.targetSubagent)) {
        return {
          allowed: false,
          reason: `${agent} is not permitted to spawn subagent '${q.targetSubagent}'.`,
        }
      }
      return { allowed: true }
    }

    return { allowed: true }
  }

  // Worktree guard: primary sessions and any agent without a rule (fail-closed).
  const isBuiltinSubagent = agent === "explore" || agent === "general"
  const isPrimary = q.isPrimarySession ?? !isBuiltinSubagent
  if (
    (isPrimary || !rule) &&
    normCwd.includes(b.worktree_marker) &&
    normAction === "write"
  ) {
    if (
      inRepo &&
      !b.worktree_coordinator.allow_write_classes.some((c) =>
        cls.matchesClass(relPath, c),
      )
    ) {
      return { allowed: false, reason: b.worktree_coordinator.deny_message }
    }
  }

  return { allowed: true }
}

export function prunedToolsForAgent(
  b: BoundariesConfig,
  agent: string | undefined,
  toolNames: readonly string[],
  skillActive?: boolean,
): string[] {
  if (!agent) return []
  const rule = b.agents[agent]
  const remove = new Set<string>()
  if (!isPrimaryAgent(b, agent)) {
    for (const t of toolNames) {
      if (isWorktreeToolName(t)) remove.add(t)
    }
  }
  if (!rule || (rule.skill_scoped && !skillActive)) return [...remove]

  for (const t of toolNames) {
    if (rule.read === "none" && (t === "read" || t === "glob" || t === "grep")) {
      remove.add(t)
    }
    if (Array.isArray(rule.read) && (t === "glob" || t === "grep")) {
      // Restricted readers (like project-orchestrator) inspect docs/plans via read
      // and delegate codebase search/source reads to junior-engineer.
      remove.add(t)
    }
    if (
      rule.write === "none" &&
      (t === "edit" || t === "write" || t === "patch" || t === "apply_patch")
    ) {
      remove.add(t)
    }
    if (rule.shell === "none" && (t === "shell" || t === "bash")) {
      remove.add(t)
    }
    if (!rule.web && (t === "webfetch" || t === "websearch")) {
      remove.add(t)
    }
    if (rule.subagents.length === 0 && (t === "subagent" || t === "task")) {
      remove.add(t)
    }
  }
  return [...remove]
}

function normalizeAction(action: string): string {
  switch (action) {
    case "read":
    case "Read":
      return "read"
    case "glob":
    case "grep":
    case "Glob":
    case "Grep":
      return "search"
    case "edit":
    case "write":
    case "patch":
    case "apply_patch":
    case "Edit":
    case "Write":
    case "NotebookEdit":
      return "write"
    case "shell":
    case "Bash":
      return "shell"
    case "webfetch":
    case "websearch":
    case "WebFetch":
    case "WebSearch":
      return "web"
    case "subagent":
    case "Agent":
    case "Task":
      return "subagent"
    default:
      return action
  }
}
