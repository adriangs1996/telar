export module telar.runtime.resources.agents.list;

import telar.runtime.dispatch;
import telar.wire.agents;

export namespace telar::runtime::resources::agents {

  // Lists the agents.
  struct List {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::QueryAgents>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
