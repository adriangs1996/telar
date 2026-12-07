export module telar.runtime.resources.agents.collect_descriptions;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.agents;
import telar.runtime.resources.agents.descriptions;

export namespace telar::runtime::resources::agents {

  // Gives the agents the descriptions of their work the worker wrote.
  struct CollectDescriptions {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<Described>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::agents::Descriptions>>, dispatch::Writes<resources::Agents>>;

    template <typename Descriptions>
    [[tbc::generic]] inline static void run(Descriptions& descriptions, resources::Agents& agents, Described /*source*/, std::uint64_t /*identity*/, const Event& /*event*/) {
      descriptions.collect(agents);
    }
  };

}
