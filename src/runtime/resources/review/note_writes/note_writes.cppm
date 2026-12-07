export module telar.runtime.resources.review.note_writes;

import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;

export namespace telar::runtime::resources::review {

  // Gives the review a hunk an agent's tool wrote, for the turn that wrote it. The runtime runs it
  // with the review's orchestration (askReview), which leaves it with workspaces.
  struct NoteWrites {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::AgentReported>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
