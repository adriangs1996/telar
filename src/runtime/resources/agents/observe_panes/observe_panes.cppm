export module telar.runtime.resources.agents.observe_panes;

import std;
import telar.runtime.dispatch;
import telar.tbc;
import telar.runtime.resources.agents;
import telar.runtime.resources.agents.observations;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::agents {

  // Follows what reaches a pane's agent and what it answers: its prompts, its status, observed
  // from what its terminal answered (PtyServiced).
  struct ObservePanes {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::InputSent>, dispatch::OnEvent<state::memory::events::PtyServiced>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Agents>, dispatch::Calls<dispatch::Of<Observing>>>;

    template <typename Observations>
    [[tbc::hot_path]] inline static void run(resources::Agents& agents, Observations& /*observing*/, const state::memory::events::InputSent& event) {
      agents.observeInput(event.pane, event.bytes);
    }

    template <typename Observations>
    [[tbc::hot_path]] inline static void run(resources::Agents& agents, Observations& observing, const state::memory::events::PtyServiced& event) {
      observing.service.observe(observing.model, agents, event.pane);
    }
  };

}
