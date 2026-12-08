export module telar.runtime.resources.completion.complete_words;

import telar.tbc;
import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.completion;
import telar.runtime.resources.completion.deliver_words;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.editor;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::completion {

  // Completes the words of a pane's line, and a command's spec.
  struct CompleteWords {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::CompleteWords, telar::RequestCommandSpec>>;
    using Announces = dispatch::Announces<state::memory::events::ClientUnreachable>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Completion>, dispatch::Reads<PaneStore>, dispatch::Calls<resources::Clients>, dispatch::Calls<ConcurrentMemory>, dispatch::RequestingClient<state::memory::ClientSession>>;

    // A shell's request let go to make room is answered with no words: it may be another client's.
    template <typename Announce>
    [[tbc::generic]] inline static void run(tbc::holds<resources::Completion&, tbc::lt::a> completion, tbc::holds<const PaneStore&, tbc::lt::a> panes, resources::Clients& clients, ConcurrentMemory& memory, state::memory::ClientSession& client, const telar::CompleteWords& request, const Announce& announce) {
      if (const auto dropped = completion.completeWords(panes, client, request)) {
        DeliverWords::shell(clients, memory, *dropped, {}, false, announce);
      }
    }

    template <typename Announce>
    [[tbc::generic]] inline static void run(tbc::holds<resources::Completion&, tbc::lt::a> completion, tbc::holds<const PaneStore&, tbc::lt::a> panes, resources::Clients& /*clients*/, ConcurrentMemory& /*memory*/, state::memory::ClientSession& client, const telar::RequestCommandSpec& request, const Announce& /*announce*/) {
      completion.requestSpec(panes, client, request);
    }
  };

}
