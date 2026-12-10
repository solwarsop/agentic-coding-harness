#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

python3 scripts/build-harness.py >/dev/null

for f in index.ts model.ts tui.tsx tsconfig.json; do
  [ -f "dist/opencode/plugins/subagent-sidebar/$f" ] || { echo "$f not found"; exit 1; }
done
grep -q '"./plugins/subagent-sidebar"' dist/opencode/opencode.jsonc || { echo "no plugin registration"; exit 1; }

mkdir -p "$tmp/plugin" "$tmp/node_modules/@opencode/plugin" "$tmp/node_modules/solid-js" "$tmp/node_modules/@opentui/solid"
cp -r dist/opencode/plugins/subagent-sidebar/* "$tmp/plugin/"

echo '{"name":"@opencode/plugin","exports":{".":"./index.js","./tui":"./tui.js"}}' > "$tmp/node_modules/@opencode/plugin/package.json"
echo 'export const Plugin = { define: (d) => d };' | tee "$tmp/node_modules/@opencode/plugin/tui.js" > "$tmp/node_modules/@opencode/plugin/index.js"

echo '{"name":"solid-js","exports":{".":"./index.js"}}' > "$tmp/node_modules/solid-js/package.json"
echo 'export function createSignal(v) { let val = v; return [()=>val, (nv)=>{val=nv;}]; }
export function createMemo(fn) { return ()=>fn(); }
export function createEffect(fn) { fn(); }
export function Show(props) { return props.when ? props.children : null; }
export function For(props) { return (props.each || []).map(props.children); }' > "$tmp/node_modules/solid-js/index.js"

echo '{"name":"@opentui/solid","exports":{".":"./index.js","./jsx-runtime":"./jsx-runtime.js","./jsx-dev-runtime":"./jsx-runtime.js"}}' > "$tmp/node_modules/@opentui/solid/package.json"
echo 'export {};' > "$tmp/node_modules/@opentui/solid/index.js"
echo 'function jsx(type, props) {
  if (type === "box" && ("onClick" in props)) throw new Error("box cannot have onClick");
  if (type === "text" && ("color" in props)) throw new Error("text cannot have color");
  return { type, props };
}
function Fragment(props) { return props.children; }
export { jsx, jsx as jsxs, jsx as jsxDEV, Fragment };' > "$tmp/node_modules/@opentui/solid/jsx-runtime.js"

cat << 'EOF' > "$tmp/run-tests.ts"
import { buildSidebarData, formatTokens, formatUsd, sumTokens, normalizeStatus } from "./plugin/model.ts";
import TuiPlugin from "./plugin/tui.tsx";
import ServerPlugin from "./plugin/index.ts";

function assert(condition: boolean, msg: string) { if (!condition) { console.error("FAIL:", msg); process.exit(1); } }

assert(formatTokens(0) === '0t', "ft 0"); assert(formatTokens(999) === '999t', "ft 999");
assert(formatTokens(1500) === '1.5kt', "ft 1.5k"); assert(formatTokens(1000) === '1kt', "ft 1k");
assert(formatTokens(1500000) === '1.5mt', "ft 1.5m"); assert(formatTokens(-1) === '0t', "ft -1");
assert(formatTokens(NaN) === '0t', "ft NaN");
assert(formatUsd(0) === '$0.00', "fu 0"); assert(formatUsd(0.005) === '<$0.01', "fu <0.01");
assert(formatUsd(1.5) === '$1.50', "fu 1.5"); assert(formatUsd(-1) === '$0.00', "fu -1");
assert(sumTokens(null) === 0, "st null"); assert(sumTokens(123.4) === 123, "st num");
assert(sumTokens({ input: 10, output: 20, reasoning: 30, cache: { read: 40, write: 50 } }) === 150, "st V2");
assert(normalizeStatus("busy") === "busy", "ns str"); assert(normalizeStatus({ type: "retry" }) === "retry", "ns V2 obj");
assert(normalizeStatus({ type: "idle" }, "succeeded") === "completed", "ns V2 succ");
assert(normalizeStatus({ type: "idle" }, null, true) === "failed", "ns V2 err");

assert(buildSidebarData(null, null).length === 0, "null/null");
assert(buildSidebarData("root", [null as any]).length === 0, "root/[null]");
assert(buildSidebarData("root", [{ id: "root" }]).length === 0, "root/[root]");
const depth2Nodes = buildSidebarData("root", [
  { id: "root", parentId: "bad", title: "Root" }, { id: "c1", parentID: "root", agent: "C1", tokens: 100 },
  { id: "c2", parentID: "c1", agent: "C2", costUsd: 10 }
]);
assert(depth2Nodes.length === 3 && depth2Nodes[2].formattedCost === "$10.00", "cycle safety");

assert(ServerPlugin.id === "subagent-sidebar", "server id");
ServerPlugin.setup({} as any);

let tabsEnabled = false; let focusCalled = ""; let navigateCalled = "";
function enforceV2(obj: any, allowed: string[], name: string) {
  return new Proxy(obj, {
    get(target, prop) {
      if (typeof prop === "symbol" || prop === "then" || prop === "catch") return target[prop];
      if (!allowed.includes(prop as string)) throw new TypeError(`Unknown V2 API access: ${name}.${prop as string}`);
      return target[prop];
    }
  });
}

const db: any = {};
const messageApi = enforceV2({ sync: () => {}, list: (id: string) => db[id]?.messages, get: () => {}, invalidate: () => {} }, ["sync", "list", "get", "invalidate"], "message");
const sessionApi = enforceV2({ list: () => [], get: (id: string) => db[id]?.info, root: () => {}, family: (id: string) => db.family, cost: (id: string) => db[id]?.totalCost, status: (id: string) => db[id]?.status, sync: () => Promise.resolve(), invalidate: () => {}, message: messageApi, pending: false }, ["list", "get", "root", "family", "cost", "status", "sync", "invalidate", "message", "pending"], "session");

assert((() => { try { (sessionApi as any).tokens; return false; } catch (e) { return true; } })(), "enforceV2 proxy works (tokens throws)");

const context = enforceV2({
  data: enforceV2({ session: sessionApi }, ["on", "listen", "session", "project", "shell", "location"], "data"),
  ui: enforceV2({
    slot: (cfg: any) => {
      try { cfg.render({ sessionID: undefined as unknown as string }); } catch (e) { assert(false, "Scen A threw: " + e); }
      db.family = ["ses_uninit", "ses_child_missing"];
      try { cfg.render({ sessionID: "ses_uninit" }); } catch (e) { assert(false, "Scen A2 threw: " + e); }

      db.family = ["ses_root"]; db["ses_root"] = { info: { id: "ses_root", title: "Root" } };
      let resB = cfg.render({ sessionID: "ses_root" });
      assert(resB === null || resB?.props?.when === false || resB?.props?.children === undefined || resB?.props?.children?.length === 0, "Scenario B failed");

      db.family = ["ses_root", "ses_orch", "ses_je", "ses_rev", "ses_fail"];
      db["ses_root"] = { info: { id: "ses_root", title: "Root" }, status: { type: "idle" } };
      db["ses_orch"] = { info: { id: "ses_orch", title: "Orchestrator", parentID: "ses_root" }, status: { type: "busy" } };
      db["ses_je"] = { info: { id: "ses_je", agent: "JE", parentID: "ses_orch", outcome: "succeeded" }, status: { type: "idle" } };
      db["ses_rev"] = { info: { id: "ses_rev", parentID: "ses_je" }, status: { type: "retry", attempt: 2 } };
      db["ses_fail"] = { info: { id: "ses_fail", parentID: "ses_root", outcome: "failed" }, status: { type: "idle" }, totalCost: 1.5, messages: [ { type: "assistant", role: "assistant", tokens: { input: 1000 }, error: "crash" } ] };
      
      let resC = cfg.render({ sessionID: "ses_root" });
      assert(resC.type.name === "Show", "Rendered tree root is Show");
      const boxNode = resC.props.children; assert(boxNode.type === "box", "Child of Show is box");
      let rows: any[] = [];
      const forNode = boxNode.props.children[1];
      forNode.type(forNode.props).forEach((r: any) => rows.push(r));
      assert(rows.length === 5, "Should render 5 rows");
      assert(rows[1].props.paddingLeft === 2 && rows[2].props.paddingLeft === 4, "Depth padding");
      assert(rows[0].props.children[0].props.children === "○", "icon root");
      assert(rows[1].props.children[0].props.children === "⟳", "icon orch");
      assert(rows[2].props.children[0].props.children === "✓", "icon je");
      assert(rows[4].props.children[0].props.children === "✗", "icon fail");
      assert(rows[1].props.children[1].props.children === "Orchestrator", "title label");
      assert(rows[4].props.children[2].props.children === "1kt", "fallback token sum");
      assert(rows[4].props.children[3].props.children === "$1.50", "fallback cost USD");

      tabsEnabled = true; rows[0].props.onMouseUp(); assert(focusCalled === "ses_root", "Tabs focus");
      tabsEnabled = false; rows[1].props.onMouseUp(); assert(navigateCalled === "ses_orch", "Router nav");
    },
    tabs: enforceV2({ enabled: () => tabsEnabled, focus: (id: string) => { focusCalled = id; }, open: () => {}, list: () => [], move: () => {}, close: () => {} }, ["enabled", "focus", "open", "list", "move", "close"], "tabs"),
    router: enforceV2({ navigate: (nav: any) => { navigateCalled = nav.sessionID; } }, ["navigate"], "router")
  }, ["toast", "dialog", "router", "tabs", "model", "slot", "panel", "format"], "ui"),
  theme: enforceV2({
    text: enforceV2({ base: "#ffffff", muted: "#888888" }, ["base", "muted"], "text")
  }, ["text", "background", "border", "diff", "syntax", "markdown"], "theme")
}, ["options", "location", "app", "client", "data", "theme", "renderer", "attention", "markdown", "keymap", "storage", "ui"], "context");

TuiPlugin.setup(context as any);
console.log("PASS: strict V2 contract tests");
EOF

run_ts() {
  if command -v bun >/dev/null 2>&1; then bun "$1"
  elif command -v opencode >/dev/null 2>&1 && BUN_BE_BUN=1 "$(command -v opencode)" -e "1" >/dev/null 2>&1; then BUN_BE_BUN=1 "$(command -v opencode)" "$1"
  else node --experimental-strip-types --no-warnings "$1"; fi
}
run_ts "$tmp/run-tests.ts"
