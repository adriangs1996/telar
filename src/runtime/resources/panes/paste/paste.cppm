export module telar.runtime.resources.panes.paste;

import std;
import telar.tbc;
import telar.ghostty.vt;
import telar.runtime.dispatch;
import telar.runtime.resources.panes.media;
import telar.runtime.resources.clients;
import telar.runtime.resources.clipboard;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.transport.connection;
import telar.wire.clipboard;
import telar.wire.runtime;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::panes {

  // Types a client's clipboard into a pane, and finishes a paste the desktop answered. It lives
  // with the panes, not the clipboard: it writes the pane's input, and the clipboard's policy is
  // what the panes call.
  struct Paste {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::PastePaneClipboard, telar::CompleteClipboardDesktop>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Writes<state::memory::Panes>, dispatch::Calls<resources::Clients>, dispatch::Calls<dispatch::Of<MediaWork>>, dispatch::RequestingClient<state::memory::ClientSession>>;

    // Only to a live pane the client shows; a listing tells the program which kinds the clipboard
    // holds, without text.
    template <typename Resource, typename Media>
    [[tbc::generic]] inline static void run(Resource& resource, state::memory::Panes& panes, resources::Clients& clients, Media& /*media*/, const state::memory::ClientSession& requester, const telar::PastePaneClipboard& request) {
      auto pane = telar::runtime::requireTerminalGeneration(panes, request.pane_id, request.pane_generation);
      const auto* client = clients.find(requester.id);
      if (client == nullptr || !resources::Clipboard::eligible(*client, pane) || pane.core.output_closed) {
        throw RequestError{FailureCode::invalid_request, "Clipboard paste requires a live visible attachment"};
      }

      if (request.listing_only) {
        // A listing begun before a mode reset completes without reading text.
        if (pane.body.terminal.pasteEvents()) {
          if (!pane.body.terminal.clipboardControl().paste({.client = client->id, .generation = client->generation}, request.primary, request.available)) {
            throw RequestError{FailureCode::resource_limit, "Clipboard response is pending"};
          }

          pane.body.resumeControl();
        }
      } else if (!request.text.empty()) {
        const bool bracketed = pane.body.terminal.mode(GHOSTTY_MODE_BRACKETED_PASTE);
        if (!resource.admitInput(pane, Resource::typedSize(bracketed, request.text, {}))) {
          throw RequestError{FailureCode::resource_limit, "Paste exceeds available pane input capacity"};
        }

        Resource::paste(pane, request.text, bracketed);
      }

      clients.noteInput(requester.id, request.pane_id);
      resource.flushInput(telar::runtime::requireTerminal(panes, request.pane_id));
      if (auto* current = clients.find(requester.id)) {
        current->connection.send(RequestCompleted{.request_id = request.request_id});
      }
    }

    // The desktop's answer to a program's clipboard read. A terminal that waited reads again, as
    // much more as its clients took of its frames; an editor is answered, and the read executed,
    // on its next refresh.
    template <typename Resource, typename Media>
    [[tbc::generic]] inline static void run(Resource& resource, state::memory::Panes& panes, resources::Clients& /*clients*/, Media& media, state::memory::ClientSession& sender, const telar::CompleteClipboardDesktop& completion) {
      if (const auto pane = resources::Clipboard::complete(panes, sender, completion)) {
        resource.flushInput(*pane);
        media.updateReadInterest(*pane);
      } else {
        static_cast<void>(resources::Clipboard::completeEditor(panes, sender, completion));
      }
    }
  };

}
