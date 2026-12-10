export interface SubagentSessionInfo {
  id: string;
  name: string;
  parentId?: string;
  status: 'busy' | 'retry' | 'idle' | 'completed' | 'failed' | 'running';
  tokens: number;
  costUsd: number;
}

export interface SidebarData {
  id: string;
  label: string;
  statusIcon: string;
  formattedTokens: string;
  formattedCost: string;
  depth: number;
}

export function formatTokens(tokens: number): string {
  if (tokens === 0) return '0t';
  if (tokens < 1000) return `${tokens}t`;
  if (tokens < 1000000) return `${(tokens / 1000).toFixed(1).replace(/\.0$/, '')}kt`;
  return `${(tokens / 1000000).toFixed(2).replace(/0+$/, '').replace(/\.$/, '')}mt`;
}

export function formatUsd(cost: number): string {
  if (cost === 0) return '$0.00';
  if (cost < 0.01) return '<$0.01';
  return `$${cost.toFixed(2)}`;
}

export function buildSidebarData(
  currentSessionId: string,
  familyNodes: SubagentSessionInfo[]
): SidebarData[] {
  // Find the root node (node with no parent or parent not in the family)
  const nodeMap = new Map<string, SubagentSessionInfo>();
  for (const node of familyNodes) {
    nodeMap.set(node.id, node);
  }

  // To find the root of the current session's tree:
  let rootId = currentSessionId;
  while (true) {
    const node = nodeMap.get(rootId);
    if (!node || !node.parentId || !nodeMap.has(node.parentId)) {
      break;
    }
    rootId = node.parentId;
  }

  const result: SidebarData[] = [];
  
  // Build a tree from the root
  const childrenMap = new Map<string, SubagentSessionInfo[]>();
  for (const node of familyNodes) {
    const pId = node.parentId;
    if (pId) {
      if (!childrenMap.has(pId)) childrenMap.set(pId, []);
      childrenMap.get(pId)!.push(node);
    }
  }

  function getStatusIcon(status: SubagentSessionInfo['status']): string {
    switch (status) {
      case 'busy':
      case 'running': return '⟳'; // or some spinner equivalent
      case 'retry': return '↻';
      case 'completed': return '✓';
      case 'failed': return '✗';
      case 'idle':
      default: return '○';
    }
  }

  function traverse(nodeId: string, depth: number) {
    const node = nodeMap.get(nodeId);
    if (node) {
      // We don't necessarily show the root if it has no children, but the instructions say
      // "returning an empty list when no subagents exist".
      // If there's only the root and no children anywhere in this tree, we return empty.
      
      result.push({
        id: node.id,
        label: node.name || 'Subagent',
        statusIcon: getStatusIcon(node.status),
        formattedTokens: formatTokens(node.tokens),
        formattedCost: formatUsd(node.costUsd),
        depth
      });
    }

    const children = childrenMap.get(nodeId) || [];
    // Sort children by id or creation, we just use the order they were provided
    for (const child of children) {
      traverse(child.id, depth + 1);
    }
  }

  const rootChildren = childrenMap.get(rootId) || [];
  if (rootChildren.length === 0) {
    // returning an empty list when no subagents exist
    return [];
  }

  traverse(rootId, 0);

  return result;
}
