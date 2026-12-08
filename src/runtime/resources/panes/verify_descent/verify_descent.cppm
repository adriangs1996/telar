export module telar.runtime.resources.panes.verify_descent;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes.descents;
import telar.runtime.state.memory.clients;
import telar.wire.pane_io;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::panes {

  // Tells whether a process descends from a pane's shell; the answer waits for the descents'
  // worker.
  struct VerifyDescent {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::VerifyPaneDescent>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Reads<PaneStore>, dispatch::RequestingClient<state::memory::ClientSession>, dispatch::Calls<dispatch::Of<resources::panes::Descents>>, dispatch::Calls<resources::Clients>>;

    template <typename Descents>
    [[tbc::generic]] inline static void run(const PaneStore& panes, state::memory::ClientSession& client, Descents& descents, resources::Clients& clients, const telar::VerifyPaneDescent& request) {
      std::remove_cvref_t<Descents>::verify(panes, client, request);
      descents.schedule(clients.sessions());
    }
  };

}
