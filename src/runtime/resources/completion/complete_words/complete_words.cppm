export module telar.runtime.resources.completion.complete_words;

import telar.runtime.dispatch;
import telar.tbc;
import telar.wire.editor;
import telar.runtime.resources.completion;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;

export namespace telar::runtime::resources::completion {

  // Completes the words of a pane's line, and a command's spec.
  struct CompleteWords {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::CompleteWords, telar::RequestCommandSpec>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Completion>, dispatch::Reads<PaneStore>, dispatch::RequestingClient<state::memory::ClientSession>>;

    // CompleteWords stays the runtime's until a client it cannot answer is dropped by an event:
    // a shell's request let go to make room may be another client's.
    static void run(tbc::holds<resources::Completion&, tbc::lt::a> completion, tbc::holds<const PaneStore&, tbc::lt::a> panes, state::memory::ClientSession& client, const telar::RequestCommandSpec& request);
  };

}
