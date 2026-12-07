export module telar.runtime.resources.review.ask_from_editor;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.agents;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes;
import telar.runtime.resources.review;
import telar.runtime.resources.review.sessions;
import telar.runtime.state.memory.client_layouts;
import telar.config.runtime;
import telar.base.memory.allocators;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::review {

  // Hands the review's worker a request an editor made.
  struct AskFromEditor {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::EditorReviewAsked>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Review>, dispatch::Reads<PaneStore>, dispatch::Reads<resources::Agents>, dispatch::Reads<AgentManifests>, dispatch::Reads<runtime::Worktrees>, dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::Calls<resources::Clients>, dispatch::Calls<ConcurrentMemory>>;

    template <typename Editors>
    [[tbc::generic]] inline static void run(resources::Review& review, const PaneStore& panes, const resources::Agents& agents, const AgentManifests& manifests, const runtime::Worktrees& worktrees, Editors& editors, resources::Clients& clients, ConcurrentMemory& memory, const state::memory::events::EditorReviewAsked& asked) {
      const resources::Review::Sight sight{.panes = panes, .agents = agents, .manifests = manifests, .worktrees = worktrees};
      ReviewRequest request{memory};

      request.kind = ReviewRequestKind::editor;
      request.pane = asked.pane;
      request.text.assign(asked.text);
      request.path.assign(asked.path);
      review.ask(std::move(request), sight, editors, clients.sessions());
    }
  };

}
