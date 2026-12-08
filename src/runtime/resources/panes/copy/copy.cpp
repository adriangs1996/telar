module telar.runtime.resources.panes.copy;

import std;
import telar.runtime.terminal.text_reader;
import telar.wire.vocabulary;

namespace telar::runtime::resources::panes {

  void Copy::run(ConcurrentMemory& memory, state::memory::Panes& panes, state::memory::ClientSession& client, const telar::CopySelection& request) {
    if (client.attachment(request.pane_id) == nullptr) {
      return;
    }

    auto pane = telar::runtime::requireTerminal(panes, request.pane_id);
    constexpr std::size_t clipboard_limit = std::size_t{1024} * 1024;
    TextReader reader{memory, pane.body.terminal, clipboard_limit};

    reader.copy(request);
    if (reader.truncated()) {
      throw RequestError{FailureCode::resource_limit, "Selection exceeds the clipboard limit"};
    }

    client.clipboard.replace(pane.core.id, reader.bytes());
  }

}
