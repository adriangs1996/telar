module telar.runtime.resources.agents.list;

namespace telar::runtime::resources::agents {

  void List::run(state::memory::ClientSession& client, const telar::QueryAgents& /*request*/) noexcept {
    client.agent_snapshot_requested = true;
  }

}
