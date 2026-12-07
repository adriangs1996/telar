export module telar.runtime.resources.agents.observe_panes;

import std;
import telar.runtime.dispatch;
import telar.runtime.resources.agents;
import telar.runtime.state.memory.client_layouts;

export namespace telar::runtime::resources::agents {

  // Follows what reaches a pane's agent and what it answers: its prompts, its status. What a
  // pane's terminal answered (PtyServiced) is observed by the runtime's observations of each pane,
  // which leave it in phase 6.
  struct ObservePanes {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::InputSent>, dispatch::OnEvent<state::memory::events::PtyServiced>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Agents>>;

    static void run(resources::Agents& agents, const state::memory::events::InputSent& event);
  };

}
