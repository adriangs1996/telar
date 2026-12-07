export module telar.runtime.resources.clients.list;

import telar.runtime.dispatch;
import telar.wire.clients;

export namespace telar::runtime::resources::clients {

  // Lists the clients.
  struct List {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::QueryClients>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
