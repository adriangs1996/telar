module telar.runtime.resources.panes.advance_searches;

import std;
import telar.runtime.resources.panes;
import telar.runtime.transport.connection;
import telar.wire.vocabulary;
import telar.wire.runtime;

namespace telar::runtime::resources::panes {

  std::chrono::nanoseconds AdvanceSearches::run(state::memory::Panes& panes, resources::Clients& clients, std::chrono::steady_clock::time_point /*now*/) {
    auto timeout = std::chrono::nanoseconds::max();

    for (auto* client : clients.sessions().items()) {
      if (client != nullptr && advance(panes, *client)) {
        timeout = std::chrono::nanoseconds::zero();
      }
    }

    return timeout;
  }

  bool AdvanceSearches::advance(state::memory::Panes& panes, state::memory::ClientSession& client) {
    if (!client.search) {
      return false;
    }

    try {
      const auto pane = telar::runtime::requireTerminal(panes, client.search->paneId());
      if (client.search.getMut().advance(pane.body.terminal.handle(), pane.body.terminal.contentRevision())) {
        client.connection.send(client.search.getMut().result());
        client.search.reset();
      }
    } catch (const std::exception&) {
      client.connection.send(RequestFailed{.request_id = client.search->requestId(), .code = FailureCode::resource_limit, .message = "Pane search stopped; retry"});
      client.search.reset();
    }

    return client.search.hasValue();
  }

}
