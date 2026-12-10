/** @jsxImportSource @opentui/solid */
import { Plugin } from "@opencode/plugin/tui";
import { createEffect, createMemo, For, Show } from "solid-js";
import { buildSidebarData, SidebarData, SubagentSessionInfo, sumTokens } from "./model";

export default Plugin.define({
  id: "subagent-sidebar.tui",
  setup(context) {
    context.ui?.slot?.({
      append: "sidebar.content",
      render: (props) => {
        createEffect(() => {
          const sid = props?.sessionID;
          if (sid && typeof sid === "string" && sid.length > 0) {
            try {
              const p = context.data?.session?.sync?.(sid);
              if (p instanceof Promise) {
                p.catch(() => {});
              }
            } catch (e) {
              // ignore
            }
          }
        });

        const familyNodes = createMemo<SubagentSessionInfo[]>(() => {
          try {
            const sid = props?.sessionID;
            if (!sid) return [];
            const rawFamily = context.data?.session?.family?.(sid);
            const familyIds = Array.isArray(rawFamily) ? rawFamily : [];
            return familyIds.map((id) => {
              const info = context.data?.session?.get?.(id);
              const status = context.data?.session?.status?.(id);
              const messages = context.data?.session?.message?.list?.(id);
              
              const msgArray = Array.isArray(messages) ? messages : [];
              let tokens = sumTokens(info?.tokens);
              if (tokens === 0) {
                for (const m of msgArray) {
                  tokens += sumTokens(m?.tokens);
                }
              }

              let hasError = false;
              for (let i = msgArray.length - 1; i >= 0; i--) {
                const m = msgArray[i];
                if (m?.role === "assistant" || m?.type === "assistant" || ("tokens" in (m || {})) || ("error" in (m || {}))) {
                  if (m?.error) {
                    hasError = true;
                  }
                  break;
                }
              }

              let costUsd = 0;
              if (typeof info?.cost === "number" && Number.isFinite(info.cost)) {
                costUsd = info.cost;
              } else {
                const total = context.data?.session?.cost?.(id);
                if (typeof total === "number" && Number.isFinite(total)) {
                  costUsd = total;
                }
              }

              return {
                id,
                title: info?.title,
                agent: info?.agent,
                parentID: info?.parentID,
                status,
                outcome: info?.outcome,
                hasError,
                tokens,
                costUsd
              };
            });
          } catch { return []; }
        });

        const sidebarData = createMemo<SidebarData[]>(() => {
          try {
            const rows = buildSidebarData(props?.sessionID, familyNodes());
            return Array.isArray(rows) ? rows : [];
          } catch { return []; }
        });

        return (
          <Show when={(sidebarData() ?? []).length > 0}>
            <box flexDirection="column" marginTop={1}>
              <text fg={context.theme?.text?.muted ?? "#888888"}>Subagents</text>
              <For each={sidebarData() ?? []}>
                {(item) => (
                  <box 
                    flexDirection="row" 
                    paddingLeft={item.depth * 2}
                    gap={1}
                    onMouseUp={() => {
                      if (context.ui?.tabs?.enabled?.()) {
                        context.ui.tabs.focus(item.id);
                      } else {
                        context.ui?.router?.navigate?.({ type: "session", sessionID: item.id });
                      }
                    }}
                  >
                    <text fg={context.theme?.text?.base}>{item.statusIcon}</text>
                    <text flexGrow={1} fg={context.theme?.text?.base}>{item.label}</text>
                    <text fg={context.theme?.text?.muted ?? context.theme?.text?.base ?? "#888888"}>{item.formattedTokens}</text>
                    <text fg={context.theme?.text?.base ?? "#4caf50"}>{item.formattedCost}</text>
                  </box>
                )}
              </For>
            </box>
          </Show>
        );
      }
    });
  }
});
