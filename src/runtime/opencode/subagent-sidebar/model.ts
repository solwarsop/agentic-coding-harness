export interface TokenUsage {
  input?: number;
  output?: number;
  reasoning?: number;
  cache?: {
    read?: number;
    write?: number;
  };
}

export type RawSessionStatus = string | { type?: string } | null | undefined;

export interface SubagentSessionInfo {
  id?: string;
  parentID?: string;
  parentId?: string;
  name?: string;
  title?: string;
  agent?: string;
  status?: RawSessionStatus;
  outcome?: string;
  hasError?: boolean;
  tokens?: number | TokenUsage;
  costUsd?: number;
}

export interface SidebarData {
  id: string;
  label: string;
  statusIcon: string;
  formattedTokens: string;
  formattedCost: string;
  depth: number;
}

export function sumTokens(tokens?: number | TokenUsage | null): number {
  if (typeof tokens === "number") {
    return Number.isFinite(tokens) && tokens > 0 ? Math.floor(tokens) : 0;
  }
  if (tokens && typeof tokens === "object") {
    let sum = 0;
    const add = (val?: number) => {
      if (typeof val === "number" && Number.isFinite(val) && val > 0) {
        sum += val;
      }
    };
    add(tokens.input);
    add(tokens.output);
    add(tokens.reasoning);
    if (tokens.cache) {
      add(tokens.cache.read);
      add(tokens.cache.write);
    }
    return Math.floor(sum);
  }
  return 0;
}

export function normalizeStatus(
  status?: RawSessionStatus,
  outcome?: string | null,
  hasError?: boolean
): "busy" | "retry" | "idle" | "completed" | "failed" {
  const typeStr = typeof status === "string" ? status : status?.type;
  if (typeStr === "busy" || typeStr === "running") return "busy";
  if (typeStr === "retry") return "retry";
  if (typeStr === "failed" || outcome === "failed" || hasError) return "failed";
  if (typeStr === "completed" || outcome === "succeeded") return "completed";
  return "idle";
}

export function formatTokens(tokens: number): string {
  if (typeof tokens !== "number" || !Number.isFinite(tokens) || tokens <= 0) return "0t";
  if (tokens < 1000) return `${Math.floor(tokens)}t`;
  if (tokens < 1000000) return `${(tokens / 1000).toFixed(1).replace(/\.0$/, "")}kt`;
  return `${(tokens / 1000000).toFixed(2).replace(/0+$/, "").replace(/\.$/, "")}mt`;
}

export function formatUsd(cost: number): string {
  if (typeof cost !== "number" || !Number.isFinite(cost) || cost <= 0) return "$0.00";
  if (cost < 0.01) return "<$0.01";
  return `$${cost.toFixed(2)}`;
}

export function buildSidebarData(
  currentSessionId: string | undefined | null,
  familyNodes: readonly SubagentSessionInfo[] | undefined | null
): SidebarData[] {
  if (!currentSessionId || !Array.isArray(familyNodes) || familyNodes.length === 0) {
    return [];
  }

  const nodeMap = new Map<string, SubagentSessionInfo>();
  const childrenMap = new Map<string, SubagentSessionInfo[]>();

  for (const node of familyNodes) {
    if (node && typeof node.id === "string" && node.id.length > 0) {
      nodeMap.set(node.id, node);
    }
  }

  for (const node of nodeMap.values()) {
    const pId = node.parentID ?? node.parentId;
    if (pId && typeof pId === "string" && pId.length > 0) {
      if (!childrenMap.has(pId)) {
        childrenMap.set(pId, []);
      }
      childrenMap.get(pId)!.push(node);
    }
  }

  let rootId = currentSessionId;
  const rootGuards = new Set<string>();
  while (true) {
    rootGuards.add(rootId);
    const node = nodeMap.get(rootId);
    if (!node) break;
    const pId = node.parentID ?? node.parentId;
    if (!pId || !nodeMap.has(pId) || rootGuards.has(pId)) {
      break;
    }
    rootId = pId;
  }

  const rootChildren = childrenMap.get(rootId);
  if (!rootChildren || rootChildren.length === 0) {
    return [];
  }

  const result: SidebarData[] = [];
  const traverseGuards = new Set<string>();

  function traverse(nodeId: string, depth: number) {
    if (traverseGuards.has(nodeId)) return;
    traverseGuards.add(nodeId);

    const node = nodeMap.get(nodeId);
    if (node) {
      const status = normalizeStatus(node.status, node.outcome, node.hasError);
      let statusIcon = "○";
      if (status === "busy") statusIcon = "⟳";
      else if (status === "retry") statusIcon = "↻";
      else if (status === "completed") statusIcon = "✓";
      else if (status === "failed") statusIcon = "✗";

      result.push({
        id: node.id!,
        label: node.title || node.name || node.agent || "Subagent",
        statusIcon,
        formattedTokens: formatTokens(sumTokens(node.tokens)),
        formattedCost: formatUsd(typeof node.costUsd === "number" ? node.costUsd : 0),
        depth
      });
    }

    const children = childrenMap.get(nodeId);
    if (children) {
      for (const child of children) {
        if (child.id) traverse(child.id, depth + 1);
      }
    }
  }

  traverse(rootId, 0);

  return result;
}
