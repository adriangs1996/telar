export module telar.runtime.resources.panes.read_text;

import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.content;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::panes {

  // Reads a pane's text.
  struct ReadText {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ReadPane>, telar::ReadPaneRows>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<state::memory::Panes>, dispatch::RequestingClient<state::memory::ClientSession>>;

    // The text waits in the client's queue until the screen it reads is settled.
    static void run(state::memory::Panes& panes, state::memory::ClientSession& client, const telar::ReadPane& request);

    // Rows of an attached pane's scrollback, which its client draws while it scrolls.
    static void run(state::memory::Panes& panes, state::memory::ClientSession& client, const telar::ReadPaneRows& request);
  };

}
