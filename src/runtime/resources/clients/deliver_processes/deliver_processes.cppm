export module telar.runtime.resources.clients.deliver_processes;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.state.memory.clients;
import telar.runtime.resources.monitor;
import telar.runtime.host.process_table;
import telar.runtime.host.host_metrics;

export namespace telar::runtime::resources::clients {

  // Sends the clients that asked the processes' sample the monitor's worker took.
  struct DeliverProcesses {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<monitor::ProcessesRead>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<resources::Monitor<ProcessTable, NativeHostDetail>>, dispatch::Writes<state::memory::Clients>>;

    template <typename Processes>
    [[tbc::generic]] inline static void run(Processes& monitor, state::memory::Clients& clients, monitor::ProcessesRead /*source*/, std::uint64_t /*identity*/, const Event& /*event*/) {
      monitor.collect([&](std::uint64_t identity, const auto& message) {
        if (auto* client = clients.find(identity)) {
          client->connection.send(message);
        }
      });
    }
  };

}
