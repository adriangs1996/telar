module telar.runtime.resources.clients.deliver_limits;

namespace telar::runtime::resources::clients {

  void DeliverLimits::run(resources::LimitsDelivery& delivery, state::memory::Clients& clients, std::chrono::steady_clock::time_point /*now*/) {
    delivery.limits.deliver(delivery.ledger, clients);
  }

}
