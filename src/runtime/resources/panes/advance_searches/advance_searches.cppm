export module telar.runtime.resources.panes.advance_searches;

import std;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::panes {

  // Advances each client's search of a pane's text a step, before the clients are written; a
  // search that answers sends its result. The loop comes back at once while one is left.
  struct AdvanceSearches {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::deliver>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<state::memory::Panes>, dispatch::Calls<resources::Clients>>;

    static std::chrono::nanoseconds run(state::memory::Panes& panes, resources::Clients& clients, std::chrono::steady_clock::time_point now);

  private:
    // Whether the client's search is still going.
    static bool advance(state::memory::Panes& panes, state::memory::ClientSession& client);
  };

}
