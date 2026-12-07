export module telar.runtime.resources.workspaces.close_pane;

import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.pane_io;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Closes a pane the client is attached to: its program is asked to end, and the layout around it
  // closes when it exits (close_exited_panes).
  struct ClosePane {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ClosePane>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<RuntimeModel>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(RuntimeModel& model, const state::memory::ClientSession& client, const telar::ClosePane& request);
  };

}
