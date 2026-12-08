export module telar.runtime.resources.agents.interrupt;

import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.agents;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.config.runtime;
import telar.wire.agents;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::agents {

  // Interrupts a pane's agent, with the key its manifest declares, unless a window focuses the pane.
  struct Interrupt {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::InterruptAgent>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Agents>, dispatch::Calls<dispatch::Of<resources::panes::Terminals>>, dispatch::Reads<AgentManifests>, dispatch::Reads<state::memory::Clients>, dispatch::Reads<ClientLayouts>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Terminals>
    [[tbc::generic]] inline static void run(resources::Agents& agents, Terminals& terminals, const AgentManifests& manifests, const state::memory::Clients& clients, const ClientLayouts& layouts, state::memory::ClientSession& client, const telar::InterruptAgent& request) {
      const bool focused = resources::Agents::focused(clients, layouts, request.pane_id);

      agents.interrupt(manifests, terminals, client, request, focused);
    }
  };

}
