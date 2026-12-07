export module telar.runtime.resources.panes.resize;

import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.pane_io;

export namespace telar::runtime::resources::panes {

  // The size of a pane and the rows of it a client shows.
  struct Resize {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::PaneResize, telar::SetPaneViewport>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Reads<state::memory::Panes>, dispatch::RequestingClient<state::memory::ClientSession>>;

    // At or past the bottom the view follows the output, as before any scroll; a row above it
    // stays put while output grows.
    static void run(const state::memory::Panes& panes, state::memory::ClientSession& client, const telar::SetPaneViewport& request);
  };

}
