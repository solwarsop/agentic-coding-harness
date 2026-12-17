import { readFileSync, existsSync } from "node:fs"
import { resolve } from "node:path"
import type { BoundaryQuery, BoundaryResult } from "./evaluator.js"

function getFirstNonEmptyLine(content: string): string {
  for (const line of content.split("\n")) {
    const trimmed = line.trim()
    if (trimmed) return trimmed
  }
  return ""
}

function extractArgValue(args: string[], flagVariants: string[]): string | undefined {
  for (let i = 0; i < args.length; i++) {
    const arg = args[i]
    for (const flag of flagVariants) {
      if (arg === flag && i + 1 < args.length) {
        return args[i + 1]
      }
      if (arg.startsWith(`${flag}=`)) {
        return arg.substring(flag.length + 1)
      }
      if (flag === "-F" && arg.startsWith("-F") && arg.length > 2 && arg[2] !== "=") {
        return arg.substring(2)
      }
      if (flag === "-b" && arg.startsWith("-b") && arg.length > 2 && arg[2] !== "=") {
        return arg.substring(2)
      }
    }
  }
  return undefined
}

// Very basic tokenizer to split a shell command into arguments while respecting quotes
function tokenizeCommand(cmd: string): string[] {
  const tokens: string[] = []
  let currentToken = "", inSingleQuote = false, inDoubleQuote = false, escaped = false

  for (let i = 0; i < cmd.length; i++) {
    const char = cmd[i]
    if (escaped) { currentToken += char; escaped = false; continue }
    if (char === '\\') { escaped = true; currentToken += char; continue }
    if (char === "'" && !inDoubleQuote) { inSingleQuote = !inSingleQuote; continue }
    if (char === '"' && !inSingleQuote) { inDoubleQuote = !inDoubleQuote; continue }
    if (/\s/.test(char) && !inSingleQuote && !inDoubleQuote) {
      if (currentToken) { tokens.push(currentToken); currentToken = "" }
      continue
    }
    currentToken += char
  }
  if (currentToken) tokens.push(currentToken)
  return tokens
}

function unquote(str: string): string {
  if (!str) return str
  // Handle ANSI-C quoting $'...'
  if (str.startsWith("$'") && str.endsWith("'")) {
    str = str.substring(2, str.length - 1)
    str = str.replace(/\\n/g, "\n").replace(/\\t/g, "\t").replace(/\\r/g, "\r").replace(/\\'/g, "'").replace(/\\\\/g, "\\")
    return str
  }
  if (str.length >= 2 && ((str.startsWith("'") && str.endsWith("'")) || (str.startsWith('"') && str.endsWith('"')))) {
    str = str.substring(1, str.length - 1)
  }
  return str
}

export function enforceProgressGuard(q: BoundaryQuery): BoundaryResult | undefined {
  if (q.action !== "shell" && q.action !== "Bash" && q.action !== "shell") return undefined
  const command = q.command
  if (!command) return undefined

  // Quick check to see if we even have gh pr comment or gh issue comment
  if (!command.includes("gh") || (!command.includes("comment"))) {
    return undefined
  }

  // Handle command separators by splitting loosely and checking segments
  const segments = command.split(/(?:&&|\|\||;|\||\n|\(|\))/)

  for (const seg of segments) {
    const trimmed = seg.trim()
    if (!trimmed) continue
    
    const tokens = tokenizeCommand(trimmed)
    
    // Check if segment is a gh pr/issue comment command
    let isGhComment = false
    let ghFound = false
    for (let i = 0; i < tokens.length; i++) {
      const token = tokens[i]
      if (token === "gh") {
        ghFound = true
      }
      if (ghFound && token === "comment") {
        // Need to check if previous tokens were pr or issue
        for (let j = i - 1; j > 0; j--) {
          if (tokens[j] === "pr" || tokens[j] === "issue") {
            isGhComment = true
            break
          }
          if (tokens[j].startsWith("-")) continue // skip flags between gh and pr
        }
      }
    }
    
    if (!isGhComment) continue

    // Extract body or body-file
    const bodyTextRaw = extractArgValue(tokens, ["--body", "-b"])
    const bodyFileRaw = extractArgValue(tokens, ["--body-file", "-F"])

    let contentToCheck = ""

    if (bodyTextRaw !== undefined) {
      contentToCheck = unquote(bodyTextRaw)
    } else if (bodyFileRaw !== undefined) {
      const bodyFilePath = unquote(bodyFileRaw)
      if (bodyFilePath !== "-") {
        try {
          const absPath = resolve(q.cwd, bodyFilePath)
          if (existsSync(absPath)) {
            contentToCheck = readFileSync(absPath, "utf8")
          } else {
             // If we can't find it, we just continue; we can't definitively deny
          }
        } catch (e) {
          // ignore read errors
        }
      }
    }

    if (contentToCheck) {
      const firstLine = getFirstNonEmptyLine(contentToCheck)
      if (firstLine.startsWith("**🤖 Agent — Progress") || firstLine.startsWith("**🤖 Claude — Progress")) {
        return {
          allowed: false,
          reason: "Please use tick-progress.sh --upsert <owner/repo> <pr> <file> (or .opencode/scripts/tick-progress.sh --upsert from project root) to create or update Progress PR comments instead of gh pr comment / gh issue comment."
        }
      }
    }

    if (command.includes("**🤖 Agent — Progress") || command.includes("**🤖 Claude — Progress")) {
      return {
        allowed: false,
        reason: "Please use tick-progress.sh --upsert <owner/repo> <pr> <file> (or .opencode/scripts/tick-progress.sh --upsert from project root) to create or update Progress PR comments instead of gh pr comment / gh issue comment."
      }
    }
  }

  return undefined
}
