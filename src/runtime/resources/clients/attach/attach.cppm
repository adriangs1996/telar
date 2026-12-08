export module telar.runtime.resources.clients.attach;

import telar.runtime.dispatch;
import telar.runtime.state.memory.clients;
import telar.wire.runtime;

export namespace telar::runtime::resources::clients {

  // Attaches a client to the runtime's state.
  struct Attach {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::RequestRuntimeState>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(state::memory::ClientSession& client, const telar::RequestRuntimeState& message);
  };

}
