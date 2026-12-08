export module telar.runtime.resources.monitor.query;

import telar.runtime.dispatch;
import telar.runtime.host.host_metrics;
import telar.runtime.host.process_table;
import telar.runtime.resources.monitor;
import telar.runtime.state.memory.clients;
import telar.wire.monitor;

export namespace telar::runtime::resources::monitor {

  // Reads the monitor: the host and telar's processes.
  struct Query {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::QueryMonitor>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<Monitor<ProcessTable, NativeHostDetail>>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(Monitor<ProcessTable, NativeHostDetail>& monitor, state::memory::ClientSession& client, const telar::QueryMonitor& message);
  };

}
