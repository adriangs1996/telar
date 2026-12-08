export module telar.runtime.resources.workspaces.let_go_client;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes;
import telar.runtime.resources.workspaces;
import telar.runtime.resources.workspaces.executions;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.geometry_lease;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // A client that leaves lets go of its executions' input, the panes it followed, the tabs it
  // held and the geometry it leased.
  struct LetGoClient {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::ClientDropped>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<RuntimeModel>, dispatch::Writes<resources::Workspaces>, dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Calls<dispatch::Of<resources::workspaces::Executions>>, dispatch::Calls<resources::Clients>>;

    template <typename Panes, typename Executions>
    [[tbc::generic]] inline static void run(RuntimeModel& model, resources::Workspaces& workspaces, Panes& panes, Executions& executions, resources::Clients& clients, const state::memory::events::ClientDropped& event) {
      try {
        executions.disconnect(event.client);
      } catch (...) { // NOLINT(bugprone-empty-catch): the client's executions are let go best effort; dropping the client goes on
      }

      panes.detachAll(model, clients.sessions(), event.client);
      workspaces.releaseHeldTabs(model, panes, clients.sessions(), event.client);
      releaseAllGeometry(model.workspaces, clients.sessions(), event.client);
    }
  };

}
