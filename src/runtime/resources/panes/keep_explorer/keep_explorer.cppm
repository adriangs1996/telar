export module telar.runtime.resources.panes.keep_explorer;

import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.files;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::panes {

  // Keeps the windows of an explorer pane, which the session written to disk tells of.
  struct KeepExplorer {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::KeepExplorer>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<state::memory::Panes>, dispatch::RequestingClient<state::memory::ClientSession>>;

    // The pane is where its current window is, when that is on this machine. The count grows
    // either way: the windows are part of the session written to disk, which it tells of.
    static void run(state::memory::Panes& panes, const state::memory::ClientSession& client, const telar::KeepExplorer& request);
  };

}
