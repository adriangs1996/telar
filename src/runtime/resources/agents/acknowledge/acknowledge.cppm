export module telar.runtime.resources.agents.acknowledge;

import telar.runtime.dispatch;
import telar.wire.agents;

export namespace telar::runtime::resources::agents {

  // Marks that a person saw what an agent asked for.
  struct Acknowledge {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::AcknowledgeAgent>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
