/** @jsxImportSource @opentui/solid */
import { Plugin } from "@opencode/plugin/tui";
import { createEffect, createMemo, For, Show } from "solid-js";
import { buildSidebarData, SidebarData, SubagentSessionInfo, sumTokens, NormalizedSessionStatus } from "./model";

function statusColor(theme: any, status: NormalizedSessionStatus): string {
  if (status === "completed") return theme?.text?.feedback?.success?.base ?? "#7fd88f";
  if (status === "failed") return theme?.text?.feedback?.error?.base ?? "#e06c75";
  if (status === "busy") return theme?.text?.feedback?.info?.base ?? "#7699fe";
  if (status === "retry") return theme?.text?.feedback?.warning?.base ?? "#f5a742";
  return theme?.text?.muted ?? "#808080";
}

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
              // Ensure we don't crash the sidebar if session sync fails
              const p = context.data?.session?.sync?.(sid);
              if (p instanceof Promise) p.catch(() => {});
            } catch (e) {}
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
                for (const m of msgArray) tokens += sumTokens(m?.tokens);
              }

              let hasError = false;
              let errorChecked = false;
              let msgAgent: string | undefined;
              let msgModel: any;
              let msgVariant: string | undefined;

              for (let i = msgArray.length - 1; i >= 0; i--) {
                const m = msgArray[i];
                if (m?.role === "assistant" || m?.type === "assistant" || m?.model != null || m?.agent != null) {
                  if (!errorChecked) {
                    errorChecked = true;
                    hasError = Boolean(m?.error);
                  }
                  if (!msgAgent && m?.agent) msgAgent = m.agent;
                  if (!msgModel && m?.model) msgModel = m.model;
                  if (!msgVariant && m?.variant) msgVariant = m.variant;
                  if (errorChecked && msgAgent && msgModel && msgVariant) break;
                }
              }

              let costUsd = 0;
              if (typeof info?.cost === "number" && Number.isFinite(info.cost)) {
                costUsd = info.cost;
              } else {
                const total = context.data?.session?.cost?.(id);
                if (typeof total === "number" && Number.isFinite(total)) costUsd = total;
              }

              return {
                id, title: info?.title, name: info?.name,
                agent: info?.agent ?? msgAgent,
                model: msgModel ?? info?.model,
                variant: msgVariant ?? info?.variant,
                parentID: info?.parentID, parentId: info?.parentId,
                status, outcome: info?.outcome, hasError, tokens, costUsd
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
              <text fg={context.theme?.text?.muted ?? "#808080"}>Subagents</text>
              <For each={sidebarData() ?? []}>
                {(item) => {
                  const t = context.theme;
                  const descColor = t?.text?.base ?? "#eeeeee";
                  const tokensColor = t?.syntax?.operator ?? t?.markdown?.linkText ?? "#56b6c2";
                  const costColor = t?.text?.feedback?.warning?.base ?? t?.syntax?.number ?? "#f5a742";
                  const roleColor = t?.text?.feedback?.info?.base ?? t?.markdown?.link ?? "#7699fe";
                  const modelColor = t?.syntax?.keyword ?? t?.markdown?.heading ?? "#9d7cd8";

                  return (
                    <box 
                      flexDirection="column" 
                      paddingLeft={Math.max(0, item.depth - 1) * 2}
                      marginTop={1}
                      onMouseUp={() => {
                        if (context.ui?.tabs?.enabled?.()) {
                          context.ui.tabs.focus(item.id);
                        } else {
                          context.ui?.router?.navigate?.({ type: "session", sessionID: item.id });
                        }
                      }}
                    >
                      <box flexDirection="row" alignItems="flex-start" gap={1}>
                        <text fg={statusColor(t, item.status)}>{item.statusIcon}</text>
                        <box flexDirection="column" width={item.descriptionWidth}>
                          <For each={item.descriptionLines}>
                            {(line) => (
                              <text wrapMode="none" truncate={true} fg={descColor}>
                                {line}
                              </text>
                            )}
                          </For>
                        </box>
                        <text wrapMode="none" fg={tokensColor}>{item.formattedTokens}</text>
                        <text wrapMode="none" fg={costColor}>{item.formattedCost}</text>
                      </box>
                      <Show when={item.agentRole.length > 0}>
                        <box paddingLeft={2}>
                          <text wrapMode="none" truncate={true} fg={roleColor}>{item.agentRole}</text>
                        </box>
                      </Show>
                      <Show when={item.backendModel.length > 0}>
                        <box paddingLeft={2}>
                          <text wrapMode="none" truncate={true} fg={modelColor}>{item.backendModel}</text>
                        </box>
                      </Show>
                    </box>
                  );
                }}
              </For>
            </box>
          </Show>
        );
      }
    });
  }
});
