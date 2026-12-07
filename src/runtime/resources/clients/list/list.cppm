export module telar.runtime.resources.clients.list;

import telar.runtime.dispatch;
import telar.runtime.state.memory.clients;
import telar.wire.clients;

export namespace telar::runtime::resources::clients {

  // Lists the clients.
  struct List {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::QueryClients>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<state::memory::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(state::memory::Clients& clients, state::memory::ClientSession& client, const telar::QueryClients& message);
  };

}
