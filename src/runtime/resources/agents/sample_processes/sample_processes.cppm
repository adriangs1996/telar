export module telar.runtime.resources.agents.sample_processes;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.agents;
import telar.runtime.resources.monitor;
import telar.runtime.host.process_table;
import telar.runtime.host.host_metrics;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::agents {

  // Asks the monitor's worker for a sample of the processes when one is due: each pane's shell,
  // whether an agent works in it now, and the clients connected, telar's processes too.
  struct SampleProcesses {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::settle>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<resources::Monitor<ProcessTable, NativeHostDetail>>, dispatch::Reads<PaneStore>, dispatch::Reads<resources::Agents>, dispatch::Reads<state::memory::Clients>>;

    template <typename Processes>
    [[tbc::generic]] inline static std::chrono::nanoseconds run(Processes& monitor, const PaneStore& panes, const resources::Agents& agents, const state::memory::Clients& clients, std::chrono::steady_clock::time_point now) {
      return monitor.tick(now, [&](resources::MonitorWork& work) {
        for (const auto* pane : panes.items()) {
          if (work.root_count == work.roots.size()) {
            break;
          }

          if (pane == nullptr || pane->exit_status || pane->process_id <= 0) {
            continue;
          }

          const auto* agent = agents.find(pane->id, pane->generation);
          const auto working = agent != nullptr && agent->status != AgentStatus::done && agent->status != AgentStatus::failed;

          work.roots.atMut(work.root_count++) = {.process = pane->process_id, .pane_id = pane->id, .agent = working};
        }

        for (const auto* client : clients.items()) {
          if (work.client_count == work.clients.size()) {
            break;
          }

          if (client != nullptr && client->peer_identity) {
            work.clients.atMut(work.client_count++) = client->peer_identity->pid;
          }
        }
      });
    }
  };

}
