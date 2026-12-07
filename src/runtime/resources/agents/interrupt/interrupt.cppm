export module telar.runtime.resources.agents.interrupt;

import telar.runtime.dispatch;
import telar.wire.agents;

export namespace telar::runtime::resources::agents {

  // Interrupts a pane's agent.
  struct Interrupt {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::InterruptAgent>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
