export module telar.runtime.resources.panes.resize;

import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.pane_io;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::panes {

  // The rows of a pane a client shows. Its size is the workspaces' (workspaces/resize_pane): the
  // client that holds a workspace's geometry sizes its panes.
  struct Resize {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::SetPaneViewport>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Reads<state::memory::Panes>, dispatch::RequestingClient<state::memory::ClientSession>>;

    // At or past the bottom the view follows the output, as before any scroll; a row above it
    // stays put while output grows.
    static void run(const state::memory::Panes& panes, state::memory::ClientSession& client, const telar::SetPaneViewport& request);
  };

}
