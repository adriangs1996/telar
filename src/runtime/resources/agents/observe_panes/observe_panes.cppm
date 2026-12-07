export module telar.runtime.resources.agents.observe_panes;

import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;

export namespace telar::runtime::resources::agents {

  // Follows what reaches a pane's agent and what it answers: its prompts, its status.
  struct ObservePanes {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::InputSent>, dispatch::OnEvent<state::memory::events::PtyServiced>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
