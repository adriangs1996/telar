export module telar.runtime.resources.panes.copy;

import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.clipboard;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::panes {

  // Copies the selection of a pane the client shows into the clipboard the client is sent. It lives
  // with the panes: reading the terminal takes it as only they write it.
  struct Copy {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::CopySelection>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<ConcurrentMemory>, dispatch::Writes<state::memory::Panes>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(ConcurrentMemory& memory, state::memory::Panes& panes, state::memory::ClientSession& client, const telar::CopySelection& request);
  };

}
