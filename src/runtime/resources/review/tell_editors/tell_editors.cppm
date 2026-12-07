export module telar.runtime.resources.review.tell_editors;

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

  // Tells the editors the agents they can send a review to, when those changed.
  struct TellEditors {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<100, dispatch::Phase::deliver>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Review>, dispatch::Reads<PaneStore>, dispatch::Reads<resources::Agents>, dispatch::Reads<AgentManifests>, dispatch::Reads<runtime::Worktrees>, dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::Calls<resources::Clients>, dispatch::Reads<RuntimeModel>>;

    template <typename Editors>
    [[tbc::generic]] inline static void run(resources::Review& review, const PaneStore& panes, const resources::Agents& agents, const AgentManifests& manifests, const runtime::Worktrees& worktrees, Editors& editors, resources::Clients& clients, const RuntimeModel& model, std::chrono::steady_clock::time_point now) {
      const resources::Review::Sight sight{.panes = panes, .agents = agents, .manifests = manifests, .worktrees = worktrees};

      static_cast<void>(now);
      try {
        review.tellEditorsAgents(sight, model.workspaceRevision(), editors);
      } catch (const std::exception&) { // NOLINT(bugprone-empty-catch): an editor not told shows the agents it last heard of, and is told with the next change
      }
    }
  };

}
