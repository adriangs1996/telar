export module telar.runtime.resources.agents.deliver_sounds;

import std;
import telar.runtime.dispatch;
import telar.runtime.resources.agents;
import telar.runtime.resources.clients;

export namespace telar::runtime::resources::agents {

  // Sends the clients the sounds the agents queued.
  struct DeliverSounds {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::deliver>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Agents>, dispatch::Calls<resources::Clients>>;

    static void run(resources::Agents& agents, resources::Clients& clients, std::chrono::steady_clock::time_point now);
  };

}
