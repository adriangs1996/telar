export module telar.runtime.resources.workspaces.detach_pane;

import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.pane_io;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Lets a client stop following a pane: the workspace's geometry and views it held go with it.
  struct DetachPane {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::DetachPane>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<RuntimeModel>, dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Calls<resources::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Panes>
    [[tbc::generic]] inline static void run(RuntimeModel& model, Panes& panes, resources::Clients& clients, const state::memory::ClientSession& client, const telar::DetachPane& request) {
      panes.detach(model, clients.sessions(), {.client = client.id, .pane = request.pane_id});
    }
  };

}
