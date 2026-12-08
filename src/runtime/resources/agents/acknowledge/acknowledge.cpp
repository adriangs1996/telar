module telar.runtime.resources.agents.acknowledge;

namespace telar::runtime::resources::agents {

  void Acknowledge::run(resources::Agents& agents, const telar::AcknowledgeAgent& request) noexcept {
    agents.acknowledge(request);
  }

}
