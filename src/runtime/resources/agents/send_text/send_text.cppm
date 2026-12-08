export module telar.runtime.resources.agents.send_text;

import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.agents;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.pane_io;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::agents {

  // Types text into a pane no window focuses: a prompt from another pane's agent spends its
  // budget and says who sent it.
  struct SendText {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::SendPaneText>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Agents>, dispatch::Calls<dispatch::Of<resources::panes::Terminals>>, dispatch::Reads<WorkspaceStore>, dispatch::Reads<runtime::Worktrees>, dispatch::Reads<state::memory::Clients>, dispatch::Reads<ClientLayouts>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Terminals>
    [[tbc::generic]] inline static void run(resources::Agents& agents, Terminals& terminals, const WorkspaceStore& workspaces, const runtime::Worktrees& worktrees, const state::memory::Clients& clients, const ClientLayouts& layouts, state::memory::ClientSession& client, const telar::SendPaneText& request) {
      const bool focused = resources::Agents::focused(clients, layouts, request.pane_id);

      agents.sendText(workspaces, worktrees, terminals, client, request, focused);
    }
  };

}
