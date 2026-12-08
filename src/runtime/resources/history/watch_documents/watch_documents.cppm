export module telar.runtime.resources.history.watch_documents;

import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.html;

export namespace telar::runtime::resources::history {

  // Subscribes the client to the changes of one HTML document, or of every one.
  struct WatchDocuments {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::WatchHtml>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(state::memory::ClientSession& client, const telar::WatchHtml& request);
  };

  // Tells the clients that watch a document what the history's writer just stored of it, whoever
  // asked: the views of a document follow the program's writes and each other's.
  struct PublishDocuments {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::WorkerAnswered>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<resources::Clients>>;

    static void run(resources::Clients& clients, const state::memory::events::WorkerAnswered& answer) noexcept;
  };

}
