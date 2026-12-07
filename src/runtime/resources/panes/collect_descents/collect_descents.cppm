export module telar.runtime.resources.panes.collect_descents;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes.descents;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::panes {

  // Answers the clients whose panes' descents the worker checked.
  struct CollectDescents {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<DescentsChecked>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::panes::Descents>>, dispatch::Calls<resources::Clients>, dispatch::Reads<PaneStore>>;

    template <typename Descents>
    [[tbc::generic]] inline static void run(Descents& descents, resources::Clients& clients, const PaneStore& panes, DescentsChecked /*source*/, std::uint64_t /*identity*/, const Event& /*event*/) {
      descents.collect(clients.sessions(), panes);
    }
  };

}
