export module telar.runtime.resources.agents.collect_observations;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.agents;
import telar.runtime.resources.agents.observations;

export namespace telar::runtime::resources::agents {

  // Applies what the observations' worker saw of the panes to their agents.
  struct CollectObservations {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<Observed>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<Observing>>, dispatch::Writes<resources::Agents>>;

    template <typename Observations>
    [[tbc::generic]] inline static void run(Observations& observing, resources::Agents& agents, Observed /*source*/, std::uint64_t /*identity*/, const Event& /*event*/) {
      observing.service.collect(observing.model, agents);
    }
  };

}
