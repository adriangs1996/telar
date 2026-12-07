export module telar.runtime.resources.clients.serve;

import telar.runtime.dispatch;
import telar.runtime.resources.clients;

export namespace telar::runtime::resources::clients {

  // Reads a client's requests from its connection, or writes what waits for it.
  struct Serve {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<Connection>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
