export module telar.runtime.resources.panes.send_input;

import std;
import telar.tbc;
import telar.ghostty.vt;
import telar.base.ds;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.clipboard;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.terminal.shell_integration;
import telar.runtime.transport.connection;
import telar.wire.pane_io;
import telar.wire.runtime;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::panes {

  // Writes to a pane's program: keys, or a command typed at its prompt. Each byte it queues is
  // announced, so an agent's observer sees what reached it. SendPaneText is agents/send_text: the
  // agents decide how a line reaches the agent a pane runs.
  struct SendInput {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::PaneInput, telar::PaneCommand, telar::RunPaneCommand>>;
    using Announces = dispatch::Announces<state::memory::events::InputSent>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Writes<state::memory::Panes>, dispatch::Calls<resources::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    // Keys a client sends to a pane it shows; ignored for one it does not, or whose program exited.
    template <typename Resource, typename Announce>
    [[tbc::generic]] inline static void run(Resource& resource, state::memory::Panes& panes, resources::Clients& clients, const state::memory::ClientSession& client, const telar::PaneInput& request, const Announce& announce) {
      if (client.attachment(request.pane_id) == nullptr) {
        return;
      }

      auto pane = requireTerminal(panes, request.pane_id);
      if (pane.core.output_closed) {
        return;
      }

      if (resource.admitInput(pane, request.bytes.size())) {
        enqueueInput(pane, request.bytes);
        announce(state::memory::events::InputSent{.pane = pane.core, .bytes = request.bytes});
        pane.core.last_input = std::chrono::steady_clock::now();
        resource.flushInput(pane);
      }

      clients.noteInput(client.id, request.pane_id);
      resources::Clipboard::configure(clients.table(), requireTerminal(panes, request.pane_id));
    }

    // A command typed at the pane's prompt, whatever came of it.
    template <typename Resource, typename Announce>
    [[tbc::generic]] inline static void run(Resource& resource, state::memory::Panes& panes, resources::Clients& clients, const state::memory::ClientSession& client, const telar::PaneCommand& request, const Announce& announce) {
      static_cast<void>(command(resource, panes, clients, client, request, announce));
    }

    // A command the client answers for: RequestCompleted once typed, RequestFailed when it was
    // not, so the editor keeps a command the pane refused instead of losing it.
    template <typename Resource, typename Announce>
    [[tbc::generic]] inline static void run(Resource& resource, state::memory::Panes& panes, resources::Clients& clients, const state::memory::ClientSession& client, const telar::RunPaneCommand& request, const Announce& announce) {
      switch (command(resource, panes, clients, client, request, announce)) {
      case Admission::typed:
        requireClient(clients.table(), client.id).connection.send(RequestCompleted{.request_id = request.request_id});
        return;
      case Admission::not_shown:
        throw RequestError{FailureCode::invalid_request, "The pane is not attached to this client"};
      case Admission::exited:
        throw RequestError{FailureCode::pane_exited, "Pane process has exited"};
      case Admission::queue_full:
        Resource::refuseFullQueue(requireClient(clients.table(), client.id), request.request_id);
        return;
      }
    }

  private:
    // What became of a command: typed, or not, as the client does not show the pane, its program
    // exited, or its input queue holds its limit because the program is not reading.
    enum class Admission : std::uint8_t {
      typed,
      not_shown,
      exited,
      queue_full,
    };

    // Its text is recorded for the command's history, then typed as a prompt line sent with
    // SendPaneText is.
    template <typename Resource, typename Command, typename Announce>
    [[tbc::generic]] inline static Admission command(Resource& resource, state::memory::Panes& panes, resources::Clients& clients, const state::memory::ClientSession& client, const Command& request, const Announce& announce) {
      if (client.attachment(request.pane_id) == nullptr) {
        return Admission::not_shown;
      }

      auto pane = requireTerminal(panes, request.pane_id);
      if (pane.core.output_closed) {
        return Admission::exited;
      }

      const bool paste = pane.body.terminal.mode(GHOSTTY_MODE_BRACKETED_PASTE);
      ds::Array<Byte, Resource::encoded_key_bytes> encoded_enter{};
      const auto enter = pane.body.terminal.encodeKey(GHOSTTY_KEY_ENTER, 0, encoded_enter.viewMut());
      // Keys that reached the shell's line editor while the client's was not up would run before
      // the command: its integration reports them and clears the line first. Not while a command
      // runs, which would read the key.
      const auto& zones = pane.body.shell_zones;
      const auto clear = zones && !zones->running() ? byteView(typeahead_flush_key) : std::span<const Byte>{};
      // Without bracketed paste (bash 3.2, readline or zsh with it off) a newline in the text
      // is Enter: the shell would run each line as a command of its own, with a block each,
      // while the history records the text as one. Quoted, the line editor holds the whole text
      // as one line, as a paste gives it. fish always pastes, and binds ^V to its clipboard.
      const auto shell = pane.body.shell_state.shell;
      const auto controls = static_cast<std::size_t>(std::ranges::count_if(request.text, Resource::controlByte));
      const bool quote = !paste && controls != 0 && (shell == IntegratedShell::zsh || shell == IntegratedShell::bash);
      const bool admitted = resource.admitInput(pane, clear.size() + Resource::typedSize(paste, request.text, enter) + (quote ? controls : 0));

      if (admitted) {
        pane.body.submitCommand(request.text);
        Resource::type(pane, {.clear = clear, .paste = paste, .quote = quote, .text = request.text, .enter = enter}, [&announce](const Pane& typed, std::span<const Byte> bytes) {
          announce(state::memory::events::InputSent{.pane = typed, .bytes = bytes});
        });

        pane.core.last_input = std::chrono::steady_clock::now();
        resource.flushInput(pane);
      }

      clients.noteInput(client.id, request.pane_id);
      resources::Clipboard::configure(clients.table(), requireTerminal(panes, request.pane_id));
      return admitted ? Admission::typed : Admission::queue_full;
    }
  };

}
