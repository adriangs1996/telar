export module telar.runtime.resources.review.deliver_results;

import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.agents;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes;
import telar.runtime.resources.review;
import telar.runtime.resources.review.sessions;
import telar.runtime.resources.workspaces;
import telar.runtime.state.memory.client_layouts;
import telar.config.runtime;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::review {

  // Hands out what the review's worker answered: to the editors, the windows that drive them, the
  // client that asked, and the agent its comments go to.
  struct DeliverResults {
    using Triggers = dispatch::Triggers<dispatch::OnFinished<ReviewResult>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Review>, dispatch::Reads<PaneStore>, dispatch::Reads<resources::Agents>, dispatch::Reads<AgentManifests>, dispatch::Reads<runtime::Worktrees>, dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::Calls<resources::Clients>, dispatch::Calls<dispatch::Of<resources::workspaces::Tabs>>, dispatch::Calls<dispatch::Of<resources::agents::Prompts>>>;

    template <typename Editors, typename Tabs, typename Prompts>
    [[tbc::generic]] inline static void run(resources::Review& review, const PaneStore& panes, const resources::Agents& agents, const AgentManifests& manifests, const runtime::Worktrees& worktrees, Editors& editors, resources::Clients& clients, Tabs& tabs, Prompts& prompts, ReviewResult& result) {
      const resources::Review::Sight sight{.panes = panes, .agents = agents, .manifests = manifests, .worktrees = worktrees};

      review.reviewed(result, sight, editors, clients.sessions(), tabs, prompts);
    }
  };

}
