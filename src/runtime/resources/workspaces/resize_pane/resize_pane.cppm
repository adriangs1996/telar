export module telar.runtime.resources.workspaces.resize_pane;

import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.pane_io;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Gives a pane the size its client shows it at: the client that holds the workspace's geometry
  // sizes it.
  struct ResizePane {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::PaneResize>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<RuntimeModel>, dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Panes>
    [[tbc::generic]] inline static void run(RuntimeModel& model, Panes& panes, state::memory::ClientSession& client, const telar::PaneResize& request) {
      panes.resize(model, client, request);
    }
  };

}
