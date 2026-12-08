export module telar.runtime.resources.monitor.control_process;

import telar.runtime.dispatch;
import telar.runtime.host.host_metrics;
import telar.runtime.host.process_table;
import telar.runtime.resources.monitor;
import telar.runtime.state.memory.clients;
import telar.wire.monitor;

export namespace telar::runtime::resources::monitor {

  // Signals a process or changes its priority.
  struct ControlProcess {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::RequestProcessSignal>, dispatch::Control<telar::RequestProcessPriority>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<Monitor<ProcessTable, NativeHostDetail>>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(Monitor<ProcessTable, NativeHostDetail>& monitor, state::memory::ClientSession& client, const telar::RequestProcessSignal& message);
    static void run(Monitor<ProcessTable, NativeHostDetail>& monitor, state::memory::ClientSession& client, const telar::RequestProcessPriority& message);
  };

}
