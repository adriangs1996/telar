export module telar.runtime.resources.limits.report;

import telar.runtime.dispatch;
import telar.runtime.resources.limits;
import telar.runtime.state.memory.clients;
import telar.runtime.state.memory.limits;
import telar.wire.runtime;

export namespace telar::runtime::resources::limits {

  // Takes a limit a client reached.
  struct Report {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ReportLimit>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<state::memory::Limits>, dispatch::Calls<resources::Limits>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(state::memory::Limits& reached, resources::Limits& limits, state::memory::ClientSession& client, const telar::ReportLimit& message);
  };

}
