export module telar.runtime.resources.panes.search_text;

import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.content;

export namespace telar::runtime::resources::panes {

  // Searches a pane's text: a request starts the search, and each turn of the loop advances it
  // a step until it answers, so a long scrollback never holds the loop.
  struct SearchText {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::SearchPane>, dispatch::Control<telar::SearchPaneRows>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<state::memory::Panes>, dispatch::RequestingClient<state::memory::ClientSession>>;

    // A search of the whole scrollback; one started before it is superseded.
    static void run(state::memory::Panes& panes, state::memory::ClientSession& client, const telar::SearchPane& request);

    // A search of some rows of it.
    static void run(state::memory::Panes& panes, state::memory::ClientSession& client, const telar::SearchPaneRows& request);

    // A step of the client's search; whether it has more to do.
    static bool advance(state::memory::Panes& panes, state::memory::ClientSession& client);
  };

}
