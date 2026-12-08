module telar.runtime.resources.monitor.query;

import std;

namespace telar::runtime::resources::monitor {

  void Query::run(Monitor<ProcessTable, NativeHostDetail>& monitor, state::memory::ClientSession& client, const telar::QueryMonitor& message) {
    monitor.query(client.id, message, std::chrono::steady_clock::now());
  }

}
