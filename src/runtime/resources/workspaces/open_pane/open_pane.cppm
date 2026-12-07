export module telar.runtime.resources.workspaces.open_pane;

import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes;
import telar.runtime.resources.workspaces;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.pane_io;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Opens a pane in a workspace's tab and attaches the client to it, or attaches it to the pane
  // already there.
  struct OpenPane {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::OpenPane, telar::CreatePane>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Workspaces>, dispatch::Writes<RuntimeModel>, dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Calls<resources::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& workspaces, RuntimeModel& model, Panes& panes, resources::Clients& clients, const state::memory::ClientSession& client, const telar::OpenPane& request) {
      workspaces.open(model, panes, clients.sessions(), client.id, request);
    }

    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& workspaces, RuntimeModel& model, Panes& panes, resources::Clients& clients, const state::memory::ClientSession& client, const telar::CreatePane& request) {
      workspaces.createPane(model, panes, clients.sessions(), client.id, request);
    }
  };

}
