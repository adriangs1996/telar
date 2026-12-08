export module telar.runtime.resources.limits.query;

import telar.runtime.dispatch;
import telar.runtime.state.memory.clients;
import telar.wire.runtime;

export namespace telar::runtime::resources::limits {

  // Lists the limits the runtime reached.
  struct Query {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::QueryLimits>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(state::memory::ClientSession& client, const telar::QueryLimits& message);
  };

}
