export module telar.runtime.resources.workspaces.close_exited_panes;

import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes;
import telar.runtime.resources.workspaces;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Takes a pane whose program exited out of its tab, and the tab out of its workspace once empty.
  struct CloseExitedPanes {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::PaneExited>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Workspaces>, dispatch::Writes<RuntimeModel>, dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Calls<resources::Clients>>;

    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& workspaces, RuntimeModel& model, Panes& panes, resources::Clients& clients, const state::memory::events::PaneExited& event) {
      workspaces.closeExited(model, panes, clients.sessions(), event.pane);
    }
  };

}
