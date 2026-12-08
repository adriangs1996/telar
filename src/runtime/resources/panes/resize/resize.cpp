module telar.runtime.resources.panes.resize;

import std;
import telar.base.ds;

namespace telar::runtime::resources::panes {

  void Resize::run(const state::memory::Panes& panes, state::memory::ClientSession& client, const telar::SetPaneViewport& request) {
    if (auto* attachment = client.attachmentMut(request.pane_id)) {
      std::uint32_t bottom = 0;

      if (const auto pane = asTerminal(panes.find(request.pane_id))) {
        // The terminal's own count: the screen is captured when a frame goes out, and output read
        // since may have grown the scrollback past the row asked for.
        const auto total = static_cast<std::uint32_t>(std::min<std::size_t>(pane->body.terminal.totalRows(), std::numeric_limits<std::uint32_t>::max()));

        bottom = total - std::min<std::uint32_t>(total, pane->body.terminal.screen().rows);
      }

      attachment->viewport = request.offset >= bottom ? ds::none : ds::Option{request.offset};
      attachment->frames.requestSnapshot();
    }
  }

}
