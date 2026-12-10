import { Plugin } from "@opencode/plugin/tui";
import { createMemo, For, Show } from "solid-js";
import { box, text } from "@opentui/solid";
import { buildSidebarData, SubagentSessionInfo } from "./model";

export default Plugin.define({
  id: "subagent-sidebar.tui",
  setup(context) {
    context.ui.slot({
      append: "sidebar.content",
      render: ({ sessionID }) => {
        const familyNodes = createMemo(() => {
          const familyIds = context.data.session.family(sessionID) || [];
          return familyIds.map(id => {
            const status = context.data.session.status(id);
            const tokens = context.data.session.tokens(id) || 0;
            const costUsd = context.data.session.cost(id) || 0;
            const name = context.data.session.name(id) || "Subagent";
            const parentId = context.data.session.parentId(id);
            
            return {
              id,
              name,
              parentId,
              status,
              tokens,
              costUsd
            } as SubagentSessionInfo;
          });
        });

        const sidebarData = createMemo(() => 
          buildSidebarData(sessionID, familyNodes())
        );

        return (
          <Show when={sidebarData().length > 0}>
            <box flexDirection="column" marginTop={1}>
              <text color="gray">Subagents</text>
              <For each={sidebarData()}>
                {(item) => (
                  <box 
                    flexDirection="row" 
                    paddingLeft={item.depth * 2}
                    onClick={() => {
                      if (context.ui.tabs) {
                        context.ui.tabs.focus(item.id);
                      } else {
                        context.ui.router.navigate({ type: "session", sessionID: item.id });
                      }
                    }}
                  >
                    <text marginRight={1}>{item.statusIcon}</text>
                    <text flexGrow={1}>{item.label}</text>
                    <text color="gray" marginRight={1}>{item.formattedTokens}</text>
                    <text color="green">{item.formattedCost}</text>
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
