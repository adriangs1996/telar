export module telar.runtime.resources.clients.detach;

import telar.runtime.dispatch;
import telar.wire.clients;

export namespace telar::runtime::resources::clients {

  // Detaches a client.
  struct Detach {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::DetachClient>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
