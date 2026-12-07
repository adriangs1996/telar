export module telar.runtime.resources.agents.cancel_report;

import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.agents.deferred_reports;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::agents {

  // A report a client that left held back is not replayed.
  struct CancelReport {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::ClientDropped>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<DeferredReports>>, dispatch::Calls<resources::Clients>>;

    template <typename Reports>
    [[tbc::generic]] inline static void run(Reports& reports, resources::Clients& clients, const state::memory::events::ClientDropped& event) noexcept {
      if (auto* client = clients.find(event.client)) {
        reports.cancel(*client);
      }
    }
  };

}
