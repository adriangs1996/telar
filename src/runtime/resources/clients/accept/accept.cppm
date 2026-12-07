export module telar.runtime.resources.clients.accept;

import telar.runtime.dispatch;
import telar.runtime.resources.clients;

export namespace telar::runtime::resources::clients {

  // Takes the connections waiting on the socket clients connect to and starts their handshake.
  struct Accept {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<Listener>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
