module telar.runtime.resources.monitor.control_process;

import std;

namespace telar::runtime::resources::monitor {

  void ControlProcess::run(Monitor<ProcessTable, NativeHostDetail>& monitor, state::memory::ClientSession& client, const telar::RequestProcessSignal& message) {
    monitor.act({
        .client = client.id,
        .request_id = message.request_id,
        .process = message.process,
        .signal = message.signal,
        .peer = client.peer_identity,
    });
  }

  void ControlProcess::run(Monitor<ProcessTable, NativeHostDetail>& monitor, state::memory::ClientSession& client, const telar::RequestProcessPriority& message) {
    monitor.act({
        .client = client.id,
        .request_id = message.request_id,
        .process = message.process,
        .nice = message.nice,
        .peer = client.peer_identity,
    });
  }

}
