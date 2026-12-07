export module telar.runtime.resources.history.watch;

import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.state.memory.clients;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Subscribes the client to the history's changes.
  struct Watch {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::WatchHistory>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(state::memory::ClientSession& client, const telar::WatchHistory& request);
  };

  // Hands each change the history committed to the clients that watch it.
  struct PublishChanges {
    using Triggers = dispatch::Triggers<dispatch::OnFinished<telar::HistoryChanged>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<resources::Clients>>;

    static void run(resources::Clients& clients, const telar::HistoryChanged& change) noexcept;
  };

}
