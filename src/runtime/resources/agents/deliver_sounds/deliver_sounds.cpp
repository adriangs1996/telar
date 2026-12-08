module telar.runtime.resources.agents.deliver_sounds;

namespace telar::runtime::resources::agents {

  void DeliverSounds::run(resources::Agents& agents, resources::Clients& clients, std::chrono::steady_clock::time_point /*now*/) {
    agents.deliverSounds(clients.sessions());
  }

}
