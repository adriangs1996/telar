module telar.runtime.resources.panes.read_text;

import telar.runtime.resources.panes;
import telar.runtime.transport.connection;
import telar.wire.vocabulary;

namespace telar::runtime::resources::panes {

  void ReadText::run(state::memory::Panes& /*panes*/, state::memory::ClientSession& client, const telar::ReadPane& request) {
    client.connection.defer(request);
  }

  void ReadText::run(state::memory::Panes& panes, state::memory::ClientSession& client, const telar::ReadPaneRows& request) {
    auto pane = telar::runtime::requireTerminal(panes, request.pane_id);
    if (client.attachment(pane.core.id) == nullptr) {
      throw RequestError{FailureCode::pane_not_found, "Pane is not attached"};
    }

    client.connection.send(pane.body.scrollback_rows.read(pane.body.terminal, request));
  }

}
