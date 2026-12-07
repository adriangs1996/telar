export module telar.runtime.resources.clients.deliver_limits;

import std;
import telar.runtime.dispatch;
import telar.runtime.resources.limits;
import telar.runtime.state.memory.clients;

export namespace telar::runtime::resources::clients {

  // Records what reached a limit and shows the clients what they asked to see of it.
  struct DeliverLimits {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::deliver>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<resources::LimitsDelivery>, dispatch::Writes<state::memory::Clients>>;

    static void run(resources::LimitsDelivery& delivery, state::memory::Clients& clients, std::chrono::steady_clock::time_point now);
  };

}
