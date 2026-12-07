module telar.runtime.resources.panes.search_text;

import std;
import telar.runtime.resources.panes;
import telar.runtime.transport.connection;
import telar.wire.vocabulary;
import telar.wire.runtime;
import telar.runtime.state.memory.slot_store;

namespace telar::runtime::resources::panes {

  namespace {

    template <typename Request>
    void start(state::memory::Panes& panes, state::memory::ClientSession& client, const Request& request) {
      const auto pane = telar::runtime::requireTerminal(panes, request.pane_id);
      if (client.role == ClientRole::interactive && client.attachment(pane.core.id) == nullptr) {
        throw RequestError{FailureCode::pane_not_found, "Pane is not attached"};
      }

      if (client.search) {
        client.connection.send(RequestFailed{.request_id = client.search->requestId(), .code = FailureCode::resource_limit, .message = "Pane search superseded"});
      }

      client.search.emplace(request, pane.body.terminal.contentRevision());
    }

  }

  void SearchText::run(state::memory::Panes& panes, state::memory::ClientSession& client, const telar::SearchPane& request) {
    start(panes, client, request);
  }

  void SearchText::run(state::memory::Panes& panes, state::memory::ClientSession& client, const telar::SearchPaneRows& request) {
    start(panes, client, request);
  }

  bool SearchText::advance(state::memory::Panes& panes, state::memory::ClientSession& client) {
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
