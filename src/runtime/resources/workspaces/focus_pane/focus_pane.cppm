export module telar.runtime.resources.workspaces.focus_pane;

import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.layout;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Asks a window to focus a pane, and hears that it did.
  struct FocusPane {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::RequestPaneFocus>, telar::CompletePaneFocus>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Reads<PaneStore>, dispatch::Calls<resources::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(const PaneStore& panes, resources::Clients& clients, const state::memory::ClientSession& client, const telar::RequestPaneFocus& request);

    static void run(const PaneStore& panes, resources::Clients& clients, const state::memory::ClientSession& client, const telar::CompletePaneFocus& completion);
  };

}
