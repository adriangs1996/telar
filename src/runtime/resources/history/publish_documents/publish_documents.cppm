export module telar.runtime.resources.history.publish_documents;

import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.state.memory.client_layouts;

export namespace telar::runtime::resources::history {

  // Tells the clients that watch a document what the history's writer just stored of it, whoever
  // asked: the views of a document follow the program's writes and each other's.
  struct PublishDocuments {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::WorkerAnswered>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<resources::Clients>>;

    static void run(resources::Clients& clients, const state::memory::events::WorkerAnswered& answer) noexcept;
  };

}
