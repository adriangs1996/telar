export module telar.runtime.resources.clients.drop_unreachable;

import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;

export namespace telar::runtime::resources::clients {

  // Lets go of a client another resource could not answer. Dropping a client detaches its panes
  // and ends its executions: it runs in the runtime until those leave it.
  struct DropUnreachable {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::ClientUnreachable>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
