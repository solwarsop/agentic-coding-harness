export interface TokenUsage {
  input?: number; output?: number; reasoning?: number;
  cache?: { read?: number; write?: number; };
}

export type RawSessionStatus = string | { type?: string } | null | undefined;
export type NormalizedSessionStatus = "busy" | "retry" | "idle" | "completed" | "failed";
export type RawModelRef = string | { id?: string; modelID?: string; providerID?: string; variant?: string } | null | undefined;

export interface SubagentSessionInfo {
  id?: string; parentID?: string; parentId?: string;
  name?: string; title?: string; agent?: string;
  status?: RawSessionStatus; outcome?: string; hasError?: boolean;
  tokens?: number | TokenUsage; costUsd?: number;
  model?: RawModelRef; variant?: string;
}

export interface SidebarData {
  id: string; label: string; descriptionLines: string[]; descriptionWidth: number;
  agentRole: string; backendModel: string;
  status: NormalizedSessionStatus; statusIcon: string;
  formattedTokens: string; formattedCost: string; depth: number;
}

export function sumTokens(tokens?: number | TokenUsage | null): number {
  if (typeof tokens === "number") return Number.isFinite(tokens) && tokens > 0 ? Math.floor(tokens) : 0;
  if (tokens && typeof tokens === "object") {
    let sum = 0;
    const add = (v?: number) => { if (typeof v === "number" && Number.isFinite(v) && v > 0) sum += v; };
    add(tokens.input); add(tokens.output); add(tokens.reasoning);
    if (tokens.cache) { add(tokens.cache.read); add(tokens.cache.write); }
    return Math.floor(sum);
  }
  return 0;
}

export function normalizeStatus(status?: RawSessionStatus, outcome?: string | null, hasError?: boolean): NormalizedSessionStatus {
  const t = typeof status === "string" ? status : status?.type;
  if (t === "busy" || t === "running") return "busy";
  if (t === "retry") return "retry";
  if (t === "failed" || outcome === "failed" || hasError) return "failed";
  if (t === "completed" || outcome === "succeeded") return "completed";
  return "idle";
}

export function formatTokens(t: number): string {
  if (typeof t !== "number" || !Number.isFinite(t) || t <= 0) return "0t";
  if (t < 1000) return `${Math.floor(t)}t`;
  if (t < 1000000) return `${(t / 1000).toFixed(1).replace(/\.0$/, "")}kt`;
  return `${(t / 1000000).toFixed(2).replace(/0+$/, "").replace(/\.$/, "")}mt`;
}

export function formatUsd(c: number): string {
  if (typeof c !== "number" || !Number.isFinite(c) || c <= 0) return "$0.00";
  return c < 0.01 ? "<$0.01" : `$${c.toFixed(2)}`;
}

function truncateStr(s: string, len: number): string {
  const a = Array.from(s);
  return a.length <= len ? s : a.slice(0, len - 1).join("") + "…";
}

export function extractRoleAndDescription(node: SubagentSessionInfo, indent: number): { label: string; agentRole: string } {
  const title = node.title ?? node.name ?? "";
  const match = title.match(/\s*\(@([A-Za-z0-9_.-]+)\s+subagent\)\s*$/);
  let agentRole = truncateStr(node.agent?.trim() || (match ? match[1] : ""), Math.max(16, 28 - indent));
  let label = (match ? title.substring(0, match.index) : title).trim().replace(/\s+/g, " ");
  return { label: label || agentRole || "Subagent", agentRole };
}

export function formatBackendModel(model?: RawModelRef, fallbackVar?: string, indent: number = 0): string {
  let id = "", v = fallbackVar?.trim() || "";
  if (typeof model === "string") {
    let m = model.trim();
    const h = m.indexOf("#");
    if (h >= 0) { v = m.substring(h + 1).trim() || v; m = m.substring(0, h); }
    const s = m.indexOf("/");
    id = s >= 0 ? m.substring(s + 1) : m;
  } else if (model && typeof model === "object") {
    id = (model.id || model.modelID || "").trim();
    const s = id.indexOf("/");
    id = s >= 0 ? id.substring(s + 1) : id;
    v = (model.variant || v).trim();
  }
  if (!id) return "";
  if (v && !id.endsWith(`.${v}`)) id += `.${v}`;
  return truncateStr(id, Math.max(16, 28 - indent));
}

export function wrapDescriptionLines(text: string, maxWidth: number, maxLines: number = 2): string[] {
  let n = text.trim().replace(/\s+/g, " ");
  if (!n) return ["Subagent"];
  const lines: string[] = [];
  let cur = Array.from(n);
  for (let i = 0; i < maxLines; i++) {
    if (cur.length <= maxWidth) {
      if (cur.length > 0) lines.push(cur.join(""));
      break;
    }
    if (i === maxLines - 1) {
      lines.push(cur.slice(0, maxWidth - 1).join("").trimEnd() + "…");
      break;
    }
    let b = cur[maxWidth] === " " ? maxWidth : -1;
    if (b < 0) for (let j = maxWidth - 1; j > 0; j--) if (cur[j] === " ") { b = j; break; }
    if (b > 0) { lines.push(cur.slice(0, b).join("")); cur = cur.slice(b + 1); }
    else { lines.push(cur.slice(0, maxWidth).join("")); cur = cur.slice(maxWidth); }
    while (cur.length > 0 && cur[0] === " ") cur.shift();
  }
  return lines.length ? lines : ["Subagent"];
}

export function buildSidebarData(sessionId: string | undefined | null, family: readonly SubagentSessionInfo[] | undefined | null): SidebarData[] {
  if (!sessionId || !Array.isArray(family) || !family.length) return [];
  const nodes = new Map<string, SubagentSessionInfo>(), children = new Map<string, SubagentSessionInfo[]>();
  for (const n of family) if (n?.id) nodes.set(n.id, n);
  for (const n of nodes.values()) {
    const p = n.parentID ?? n.parentId;
    if (p) { if (!children.has(p)) children.set(p, []); children.get(p)!.push(n); }
  }
  let root = sessionId; const seen = new Set<string>();
  while (true) {
    seen.add(root); const n = nodes.get(root), p = n?.parentID ?? n?.parentId;
    if (!p || !nodes.has(p) || seen.has(p)) break; root = p;
  }
  if (!children.get(root)?.length) return [];
  const res: SidebarData[] = [], trav = new Set<string>();
  function traverse(id: string, depth: number) {
    if (trav.has(id)) return; trav.add(id);
    const n = nodes.get(id);
    if (n && depth > 0) {
      const stat = normalizeStatus(n.status, n.outcome, n.hasError);
      let ic = stat === "busy" ? "⟳" : stat === "retry" ? "↻" : stat === "completed" ? "✓" : stat === "failed" ? "✗" : "○";
      const ind = Math.max(0, depth - 1) * 2, { label, agentRole } = extractRoleAndDescription(n, ind);
      const w = Math.max(12, 16 - ind);
      res.push({
        id: n.id!, label, descriptionLines: wrapDescriptionLines(label, w), descriptionWidth: w,
        agentRole, backendModel: formatBackendModel(n.model, n.variant, ind),
        status: stat, statusIcon: ic, formattedTokens: formatTokens(sumTokens(n.tokens)),
        formattedCost: formatUsd(typeof n.costUsd === "number" ? n.costUsd : 0), depth
      });
    }
    const c = children.get(id);
    if (c) for (const ch of c) if (ch.id) traverse(ch.id, depth + 1);
  }
  traverse(root, 0); return res;
}
