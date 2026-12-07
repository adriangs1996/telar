export module telar.runtime.resources.clients.attach;

import telar.runtime.dispatch;
import telar.wire.runtime;

export namespace telar::runtime::resources::clients {

  // Attaches a client to the runtime's state.
  struct Attach {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::RequestRuntimeState>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
