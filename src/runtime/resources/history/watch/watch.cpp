module telar.runtime.resources.history.watch;

import telar.wire.runtime;

namespace telar::runtime::resources::history {

  void Watch::run(state::memory::ClientSession& client, const telar::WatchHistory& request) {
    client.watches_history = request.watch;
    client.connection.send(RequestCompleted{.request_id = request.request_id});
  }

  void PublishChanges::run(resources::Clients& clients, const telar::HistoryChanged& change) noexcept {
    clients.tellHistoryWatchers(change);
  }

}
