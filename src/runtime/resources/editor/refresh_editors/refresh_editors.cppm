export module telar.runtime.resources.editor.refresh_editors;

import std;
import telar.tbc;
import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.nvim.editor;
import telar.runtime.nvim.frames;
import telar.runtime.terminal.control;
import telar.wire.vocabulary;
import telar.wire.nvim;
import telar.wire.editor;
import telar.config.runtime;
import telar.runtime.state.memory.slot_store;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::editor {

  // What an editor needs between events: what it told the runtime besides what it drew, to the
  // client that drives it, to every window and to the other resources; what it queued outside a
  // request written to it; its directory followed; and its pane closed if Neovim could not attach.
  struct RefreshEditors {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::refresh>>;
    using Announces = dispatch::Announces<state::memory::events::EditorHeard, state::memory::events::EditorReviewAsked>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::Calls<resources::Clients>, dispatch::Calls<ConcurrentMemory>>;

    template <typename Editors, typename Announce>
    [[tbc::generic]] inline static void run(Editors& editors, resources::Clients& clients, ConcurrentMemory& memory, std::chrono::steady_clock::time_point now, const Announce& announce) {
      editors.each([&](PaneRef<NvimBody> pane) {
        relay(editors, clients.sessions(), memory, pane, now, announce);
        // What the editor queued outside a request of a client, as its theme is, is written now.
        if (pane.body.hasInput()) {
          editors.flush(pane);
        }

        const auto& screen = pane.body.editor.screen();

        // The pane's directory is the one Neovim last said it works in.
        if (pane.body.directory_at != screen.directoryAt()) {
          pane.body.directory_at = screen.directoryAt();
          if (!screen.directory().empty() && pane.core.cwd.view() != screen.directory()) {
            pane.core.cwd.assign(screen.directory());
            ++pane.core.cwd_revision;
          }
        }

        // A Neovim the editor could not attach to has nothing to show: its pane ends.
        if (pane.body.editor.state() == NvimState::failed && !pane.core.close_requested) {
          editors.fail(pane);
        }
      });
    }

  private:
    // What an editor told the runtime besides what it drew, to the client that drives it.
    template <typename Editors, typename Announce>
    [[tbc::generic]] inline static void relay(Editors& editors, state::memory::Clients& clients, ConcurrentMemory& memory, PaneRef<NvimBody> pane, std::chrono::steady_clock::time_point now, const Announce& announce) {
      const auto pulse = pane.body.editor.takePulse();
      if (pulse.listed) {
        answerBuffers(clients, memory, pane);
      }

      readClipboard(editors.controlPolicy(), clients, pane, pulse.clipboard_read, now);
      if (pulse.review) {
        pane.body.editor.takeReviews([&](std::string_view json) {
          announce(state::memory::events::EditorReviewAsked{.pane = pane.core.id, .text = json, .path = pane.core.cwd.view()});
        });
      }

      // Every window lists the files of the machine, whether it shows the editor or not.
      if (pulse.written) {
        tellWritten(clients, pane);
      }

      // Every client marks the files of every editor, whatever tab it shows.
      const auto tell_clients = [&](const NvimOpenFiles& message) {
        for (auto* client : clients.items()) {
          if (client != nullptr && client->role == ClientRole::interactive) {
            client->connection.send(message);
          }
        }
      };

      if (pulse.files) {
        tellOpenFiles(pane.core.id, pane.body.editor.screen().files(), tell_clients);
      }

      if (pulse.heard != 0) {
        announce(state::memory::events::EditorHeard{.pane = pane.core.id, .count = pulse.heard});
      }

      auto* driver = clients.find(pane.body.driver);
      if (driver == nullptr || driver->attachment(pane.core.id) == nullptr) {
        return;
      }

      // What is yanked to a clipboard register is copied where the user types when the runtime's
      // policy lets programs write the clipboard. What runs in Neovim may yank without the person,
      // so `ask` holds it back as it holds back a terminal's program while no client can ask.
      if (pulse.copied && editors.controlPolicy().clipboard_write == control::Access::allow) {
        driver->clipboard.replace(pane.core.id, byteView(pane.body.editor.clipboard()));
      }

      if (pulse.navigated) {
        driver->connection.send(NvimNavigated{.pane_id = pane.core.id, .direction = *pulse.navigated});
      }

      if (pulse.pick) {
        driver->connection.send(NvimPick{.pane_id = pane.core.id, .source = *pulse.pick});
      }

      if (pulse.opened) {
        driver->connection.send(NvimLink{.pane_id = pane.core.id, .uri = pane.body.editor.link()});
      }

      if (pulse.explore) {
        driver->connection.send(NvimExplore{.pane_id = pane.core.id, .path = pane.body.editor.explored()});
      }

      // Only a pane the runtime has: the window finds it in any tab.
      if (pulse.focus && editors.has(*pulse.focus)) {
        driver->connection.send(NvimGoTo{.pane_id = pane.core.id, .target = *pulse.focus});
      }
    }

    // A program's clipboard read, asked now or under way, advanced and answered once nothing is
    // under way.
    static void readClipboard(const control::Policy& policy, state::memory::Clients& clients, PaneRef<NvimBody> pane, bool asked, std::chrono::steady_clock::time_point now);

    // Tells every window the files an editor wrote, which it lists again.
    static void tellWritten(state::memory::Clients& clients, PaneRef<NvimBody> pane);

    // Answers a client's question about an editor's buffers with the ones its query matches.
    static void answerBuffers(state::memory::Clients& clients, ConcurrentMemory& memory, PaneRef<NvimBody> pane);
  };

}
