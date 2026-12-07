export module telar.runtime.resources.clients.admit;

import telar.runtime.dispatch;
import telar.runtime.resources.clients;

export namespace telar::runtime::resources::clients {

  // Advances a connection's handshake, and admits it as a client once it ends.
  struct Admit {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<Handshake>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
