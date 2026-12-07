export module telar.runtime.resources.review.note_writes;

import telar.runtime.dispatch;
import telar.runtime.resources.review;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::review {

  // Gives the review a hunk an agent's tool wrote, for the turn that wrote it.
  struct NoteWrites {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::AgentReported>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Review>, dispatch::Reads<PaneStore>>;

    static void run(resources::Review& review, const PaneStore& panes, const state::memory::events::AgentReported& event);
  };

}
