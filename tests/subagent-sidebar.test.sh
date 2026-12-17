#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

python3 scripts/build-harness.py >/dev/null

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

cat << 'EOF2' > "$tmp/run-tests.ts"
import { buildSidebarData, formatTokens, formatUsd, sumTokens, normalizeStatus, wrapDescriptionLines, formatBackendModel } from "./plugin/model.ts";
import TuiPlugin from "./plugin/tui.tsx";

function assert(condition: boolean, msg: string) { if (!condition) { console.error("FAIL:", msg); process.exit(1); } }

// wrapDescriptionLines tests
const w1 = wrapDescriptionLines("Fix crash", 16);
assert(w1.length === 1 && w1[0] === "Fix crash", "wrap short");
const w2 = wrapDescriptionLines("Plan sidebar narrow layout", 16);
assert(w2.length === 2 && w2[0] === "Plan sidebar" && w2[1] === "narrow layout", "wrap cleanly");
const w3 = wrapDescriptionLines("Plan sidebar narrow layout with extra details that exceed two lines", 16);
assert(w3.length === 2 && w3[1].endsWith("…") && w3[1].length <= 16, "wrap trunc overflow");
const w4 = wrapDescriptionLines("superlongunbrokentokenvalue", 12);
assert(w4.length === 2 && w4[0].length <= 12 && w4[1].length <= 12 && w4[1].endsWith("…"), "wrap unbroken");

// formatBackendModel tests
assert(formatBackendModel({ providerID: "google", id: "gemini.hydrogen", variant: "high" }) === "gemini.hydrogen.high", "fb model 1");
assert(formatBackendModel({ providerID: "google", modelID: "gemini.hydrogen" }, "low") === "gemini.hydrogen.low", "fb model fallback");
assert(formatBackendModel({ providerID: "google", id: "gemini.hydrogen.high", variant: "high" }) === "gemini.hydrogen.high", "fb model duplicate variant");
assert(formatBackendModel("google/gemini.hydrogen#high") === "gemini.hydrogen.high", "fb string hash");
assert(formatBackendModel({ providerID: "anthropic", id: "claude-sonnet-4-5" }) === "claude-sonnet-4-5", "fb anthropic");

// buildSidebarData test
const bsdNodes = buildSidebarData("root", [
  { id: "root", title: "Root" },
  { id: "c1", parentID: "root", title: "Check source files (@junior-engineer subagent)" },
  { id: "c2", parentID: "c1", agent: "project-orchestrator", title: "Plan something (@some subagent)" }
]);
assert(bsdNodes.length === 2, "Exclude root");
assert(bsdNodes[0].depth === 1 && bsdNodes[0].descriptionWidth === 16 && bsdNodes[0].agentRole === "junior-engineer", "depth 1");
assert(bsdNodes[1].depth === 2 && bsdNodes[1].descriptionWidth === 14 && bsdNodes[1].agentRole === "project-orchestrator", "depth 2 explicit");
assert(bsdNodes[0].label === "Check source files", "Strips suffix");

let tabsEnabled = false; let focusCalled = ""; let navigateCalled = "";
function enforceV2(obj: any, allowed: string[], name: string) {
  return new Proxy(obj || {}, {
    get(target, prop) {
      if (typeof prop === "symbol" || prop === "then" || prop === "catch") return target[prop];
      if (!allowed.includes(prop as string)) throw new TypeError(`Unknown V2 API access: ${name}.${prop as string}`);
      return target[prop];
    }
  });
}

function makeThemeV2(vals: any) {
  const mkFbk = (v: any, n: string) => enforceV2(v, ["base", "faint"], n);
  const fbk = vals?.text?.feedback || {};
  
  const text = enforceV2({
    base: vals?.text?.base,
    muted: vals?.text?.muted,
    faint: vals?.text?.faint,
    action: vals?.text?.action,
    formfield: vals?.text?.formfield,
    feedback: enforceV2({
      success: mkFbk(fbk.success, "text.feedback.success"),
      error: mkFbk(fbk.error, "text.feedback.error"),
      info: mkFbk(fbk.info, "text.feedback.info"),
      warning: mkFbk(fbk.warning, "text.feedback.warning"),
      progress: mkFbk(fbk.progress, "text.feedback.progress")
    }, ["success", "error", "warning", "info", "progress"], "text.feedback")
  }, ["base", "muted", "faint", "action", "formfield", "feedback"], "text");

  const syntax = enforceV2(vals?.syntax, ["comment", "keyword", "function", "variable", "string", "number", "type", "operator", "punctuation"], "syntax");
  const markdown = enforceV2(vals?.markdown, ["text", "heading", "link", "linkText", "code", "blockQuote", "emphasis", "strong", "horizontalRule", "listItem", "listEnumeration", "image", "imageText", "codeBlock"], "markdown");

  return enforceV2({ text, syntax, markdown, background: vals?.background, border: vals?.border, diff: vals?.diff }, 
    ["text", "syntax", "markdown", "background", "border", "diff"], "theme");
}

const db: any = {};
const messageApi = enforceV2({ sync: () => {}, list: (id: string) => db[id]?.messages, get: () => {}, invalidate: () => {} }, ["sync", "list", "get", "invalidate"], "message");
const sessionApi = enforceV2({ list: () => [], get: (id: string) => db[id]?.info, root: () => {}, family: (id: string) => db.family, cost: (id: string) => db[id]?.totalCost, status: (id: string) => db[id]?.status, sync: () => Promise.resolve(), invalidate: () => {}, message: messageApi, pending: false }, ["list", "get", "root", "family", "cost", "status", "sync", "invalidate", "message", "pending"], "session");

const context = enforceV2({
  data: enforceV2({ session: sessionApi }, ["session"], "data"),
  ui: enforceV2({
    slot: (cfg: any) => {
      // Test 1: Real V2 theme
      context.theme = makeThemeV2({
        text: { base: "#eeeeee", muted: "#808080", feedback: { success: { base: "#7fd88f" }, error: { base: "#e06c75" }, info: { base: "#7699fe" }, warning: { base: "#f5a742" } } },
        syntax: { operator: "#56b6c2", number: "#f5a742", keyword: "#9d7cd8" },
        markdown: { linkText: "#56b6c2", link: "#7699fe", heading: "#9d7cd8" }
      });
      db.family = ["ses_root", "ses_orch", "ses_je", "ses_fail"];
      db["ses_root"] = { info: { id: "ses_root", title: "Root" }, status: { type: "idle" } };
      db["ses_orch"] = {
        info: { id: "ses_orch", title: "Plan sidebar narrow two line layout (@project-orchestrator subagent)", parentID: "ses_root", agent: "project-orchestrator", model: { providerID: "google", id: "gemini.hydrogen", variant: "high" } },
        status: { type: "completed" }, messages: []
      };
      db["ses_je"] = {
        info: { id: "ses_je", parentID: "ses_orch", title: "Sub" },
        status: { type: "idle" },
        messages: [
          { type: "assistant", error: "transient network timeout", agent: "junior-engineer", model: { providerID: "google", id: "gemini.hydrogen", variant: "low" } },
          { type: "assistant", tokens: { input: 500, output: 100 } },
          { type: "tool_result", error: "handled exit 1" }
        ]
      };
      db["ses_fail"] = {
        info: { id: "ses_fail", parentID: "ses_orch", title: "FailSub" },
        status: { type: "idle" },
        messages: [
          { type: "assistant", error: "crash", agent: "qa-engineer", model: "google/gemini.hydrogen" }
        ]
      };

      let resC = cfg.render({ sessionID: "ses_root" });
      const boxNode = resC.props.children; 
      let rows: any[] = [];
      const forNode = boxNode.props.children[1];
      forNode.type(forNode.props).forEach((r: any) => rows.push(r));
      
      const orchNode = rows[0]; // depth 1
      assert(orchNode.props.flexDirection === "column" && orchNode.props.paddingLeft === 0, "orch outer box layout");
      
      const orchTop = orchNode.props.children[0];
      assert(orchTop.props.flexDirection === "row" && orchTop.props.alignItems === "flex-start" && orchTop.props.gap === 1, "orch top row");
      
      const descCol = orchTop.props.children[1];
      assert(descCol.props.flexDirection === "column" && descCol.props.width === 16, "desc col layout 16");
      let dLines: any[] = [];
      descCol.props.children.type(descCol.props.children.props).forEach((r:any) => dLines.push(r));
      assert(dLines.length === 2 && dLines[0].props.children === "Plan sidebar" && dLines[1].props.children === "narrow two line…", "desc text 2 lines");
      
      const orchAgent = orchNode.props.children[1];
      assert(orchAgent.props.when && orchAgent.props.children.props.paddingLeft === 2 && orchAgent.props.children.props.children.props.children === "project-orchestrator", "orch agent layout");
      
      const orchModel = orchNode.props.children[2];
      assert(orchModel.props.when && orchModel.props.children.props.paddingLeft === 2 && orchModel.props.children.props.children.props.children === "gemini.hydrogen.high", "orch model layout");

      const jeNode = rows[1]; // depth 2
      assert(jeNode.props.flexDirection === "column" && jeNode.props.paddingLeft === 2, "je outer box layout 2");
      const jeTop = jeNode.props.children[0];
      assert(jeTop.props.children[0].props.children !== "✗", "je status icon NOT failed");
      assert(jeTop.props.children[2].props.children === "600t", "je sum tokens 600t");
      
      const jeDescCol = jeTop.props.children[1];
      assert(jeDescCol.props.flexDirection === "column" && jeDescCol.props.width === 14, "je desc col layout 14");

      const jeAgent = jeNode.props.children[1];
      assert(jeAgent.props.when && jeAgent.props.children.props.children.props.children === "junior-engineer", "je resolved agentRole");
      const jeModel = jeNode.props.children[2];
      assert(jeModel.props.when && jeModel.props.children.props.children.props.children === "gemini.hydrogen.low", "je resolved backendModel");

      const failNode = rows[2];
      const failTop = failNode.props.children[0];
      assert(failTop.props.children[0].props.children === "✗", "failNode status icon IS failed");
      
      const colors = new Set([
        orchNode.props.children[0].props.children[0].props.fg, // status
        orchNode.props.children[0].props.children[1].props.children.type(orchNode.props.children[0].props.children[1].props.children.props)[0].props.fg, // desc
        orchNode.props.children[0].props.children[2].props.fg, // tokens
        orchNode.props.children[0].props.children[3].props.fg, // cost
        orchNode.props.children[1].props.children.props.children.props.fg, // agent
        orchNode.props.children[2].props.children.props.children.props.fg  // model
      ]);
      assert(colors.size > 3, "sections should have distinct colors");

      // Test 2: Minimal theme fallback
      context.theme = makeThemeV2({
        text: { base: "#ffffff", muted: "#888888" }
      });
      try {
        let resM = cfg.render({ sessionID: "ses_root" });
        const rowsM: any[] = [];
        resM.props.children.props.children[1].type(resM.props.children.props.children[1].props).forEach((r: any) => rowsM.push(r));
        assert(rowsM.length === 3, "Minimal theme renders safely without throwing");
      } catch (e) {
        assert(false, "Minimal theme threw: " + e);
      }

      tabsEnabled = true; rows[0].props.onMouseUp(); assert(focusCalled === "ses_orch", "Tabs focus");
      tabsEnabled = false; rows[1].props.onMouseUp(); assert(navigateCalled === "ses_je", "Router nav");
    },
    tabs: enforceV2({ enabled: () => tabsEnabled, focus: (id: string) => { focusCalled = id; }, open: () => {}, list: () => [], move: () => {}, close: () => {} }, ["enabled", "focus", "open", "list", "move", "close"], "tabs"),
    router: enforceV2({ navigate: (nav: any) => { navigateCalled = nav.sessionID; } }, ["navigate"], "router")
  }, ["toast", "dialog", "router", "tabs", "model", "slot", "panel", "format"], "ui"),
  theme: undefined as any
}, ["options", "location", "app", "client", "data", "theme", "renderer", "attention", "markdown", "keymap", "storage", "ui"], "context");

TuiPlugin.setup(context as any);
console.log("PASS: strict V2 contract tests");
EOF2

run_ts() {
  if command -v bun >/dev/null 2>&1; then bun "$1"
  elif command -v opencode >/dev/null 2>&1 && BUN_BE_BUN=1 "$(command -v opencode)" -e "1" >/dev/null 2>&1; then BUN_BE_BUN=1 "$(command -v opencode)" "$1"
  else node --experimental-strip-types --no-warnings "$1"; fi
}
run_ts "$tmp/run-tests.ts"
