export module telar.runtime.resources.workspaces.open_explorer;

import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes;
import telar.runtime.resources.workspaces;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.files;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Opens an explorer pane beside a tab's panes; a tab has one at most.
  struct OpenExplorer {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::CreateExplorerPane>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Workspaces>, dispatch::Writes<RuntimeModel>, dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Calls<resources::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& workspaces, RuntimeModel& model, Panes& panes, resources::Clients& clients, const state::memory::ClientSession& client, const telar::CreateExplorerPane& request) {
      workspaces.createExplorer(model, panes, clients.sessions(), client.id, request);
    }
  };

}
