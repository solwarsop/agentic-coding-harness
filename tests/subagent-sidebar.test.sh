#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

echo "Testing subagent-sidebar plugin build & model..."

# 1. Test build integration
python3 scripts/build-harness.py >/dev/null

if [ ! -f "dist/opencode/plugins/subagent-sidebar/index.ts" ]; then
    echo "dist/opencode/plugins/subagent-sidebar/index.ts not found"
    exit 1
fi
if [ ! -f "dist/opencode/plugins/subagent-sidebar/model.ts" ]; then
    echo "dist/opencode/plugins/subagent-sidebar/model.ts not found"
    exit 1
fi
if [ ! -f "dist/opencode/plugins/subagent-sidebar/tui.tsx" ]; then
    echo "dist/opencode/plugins/subagent-sidebar/tui.tsx not found"
    exit 1
fi

if ! grep -q '"./plugins/subagent-sidebar"' dist/opencode/opencode.jsonc; then
    echo "opencode.jsonc missing plugin registration"
    exit 1
fi

# 2. Test model functions with ts runtime
cat << 'EOF' > /tmp/test-subagent-sidebar.ts
import { buildSidebarData, formatTokens, formatUsd, SubagentSessionInfo } from "MODEL_PATH";

function assert(condition: boolean, msg: string) {
    if (!condition) {
        console.error("FAIL:", msg);
        process.exit(1);
    }
}

// Test formatting
assert(formatTokens(0) === '0t', "formatTokens 0");
assert(formatTokens(999) === '999t', "formatTokens 999");
assert(formatTokens(1500) === '1.5kt', "formatTokens 1.5k");
assert(formatTokens(1000) === '1kt', "formatTokens 1k");
assert(formatTokens(1500000) === '1.5mt', "formatTokens 1.5m");

assert(formatUsd(0) === '$0.00', "formatUsd 0");
assert(formatUsd(0.005) === '<$0.01', "formatUsd <0.01");
assert(formatUsd(1.5) === '$1.50', "formatUsd 1.5");

// Test buildSidebarData
const noAgents: SubagentSessionInfo[] = [{
    id: "root",
    name: "project-orchestrator",
    status: "idle",
    tokens: 0,
    costUsd: 0
}];

assert(buildSidebarData("root", noAgents).length === 0, "No subagents should return empty");

const depth2: SubagentSessionInfo[] = [
    { id: "root", name: "project-orchestrator", status: "idle", tokens: 100, costUsd: 0.1 },
    { id: "child1", name: "junior-engineer", parentId: "root", status: "running", tokens: 500, costUsd: 0.5 },
    { id: "child2", name: "code-reviewer", parentId: "root", status: "completed", tokens: 200, costUsd: 0.2 },
    { id: "grandchild", name: "web-researcher", parentId: "child1", status: "failed", tokens: 50, costUsd: 0.05 }
];

const result = buildSidebarData("child1", depth2);
assert(result.length === 4, "Should build full tree even if current is child1");
assert(result[0].id === "root" && result[0].depth === 0, "Root has depth 0");
assert(result[1].id === "child1" && result[1].depth === 1, "Child 1 has depth 1");
assert(result[2].id === "grandchild" && result[2].depth === 2, "Grandchild has depth 2");
assert(result[3].id === "child2" && result[3].depth === 1, "Child 2 has depth 1");

console.log("PASS: subagent-sidebar model tests");
EOF

sed -i.bak "s|MODEL_PATH|$(pwd)/dist/opencode/plugins/subagent-sidebar/model.ts|g" /tmp/test-subagent-sidebar.ts

# Find a TypeScript runtime (bun, embedded Bun in opencode binary, or node >= 22.6).
run_ts() {
  local script_file="$1"
  shift
  if command -v bun >/dev/null 2>&1; then
    bun "$script_file" "$@"
  elif command -v opencode >/dev/null 2>&1 && BUN_BE_BUN=1 "$(command -v opencode)" -e "1" >/dev/null 2>&1; then
    BUN_BE_BUN=1 "$(command -v opencode)" "$script_file" "$@"
  elif command -v node >/dev/null 2>&1; then
    node --experimental-strip-types "$script_file" "$@"
  else
    echo "error: no TypeScript runtime found (need bun, opencode, or node)" >&2
    return 99
  fi
}

run_ts /tmp/test-subagent-sidebar.ts
