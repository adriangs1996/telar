export module telar.runtime.resources.agents.list;

import telar.runtime.dispatch;
import telar.runtime.state.memory.clients;
import telar.wire.agents;

export namespace telar::runtime::resources::agents {

  // Lists the agents: the client is sent their snapshot with its next write.
  struct List {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::QueryAgents>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(state::memory::ClientSession& client, const telar::QueryAgents& request) noexcept;
  };

}
