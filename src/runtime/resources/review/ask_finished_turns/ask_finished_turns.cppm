export module telar.runtime.resources.review.ask_finished_turns;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.agents;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes;
import telar.runtime.resources.review;
import telar.runtime.state.memory.client_layouts;
import telar.config.runtime;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::review {

  // Asks for a review of each agent's turn that finished, when its editor asked for them.
  struct AskFinishedTurns {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::settle>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Review>, dispatch::Reads<PaneStore>, dispatch::Reads<resources::Agents>, dispatch::Reads<AgentManifests>, dispatch::Reads<runtime::Worktrees>, dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::Calls<resources::Clients>>;

    template <typename Editors>
    [[tbc::generic]] inline static void run(resources::Review& review, const PaneStore& panes, const resources::Agents& agents, const AgentManifests& manifests, const runtime::Worktrees& worktrees, Editors& editors, resources::Clients& clients, std::chrono::steady_clock::time_point now) {
      const resources::Review::Sight sight{.panes = panes, .agents = agents, .manifests = manifests, .worktrees = worktrees};

      static_cast<void>(now);
      review.askFinishedTurns(sight, editors, clients.sessions());
    }
  };

}
