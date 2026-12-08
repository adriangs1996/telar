module;
#include "telar_platform/trace_macro.hpp"

#include "telar_base/diagnostics/config.hpp"

module telar.runtime.resources.clipboard;

import std;
import telar.runtime.state.memory.slot_store;
import telar.runtime.terminal.control;
import telar.render.document;
import telar.wire.nvim;
import telar.platform.paths;
import telar.base.ds;
import telar.runtime.transport.connection;

namespace telar::runtime {
  using namespace state::memory;
}

namespace telar::runtime::resources {

  namespace {

    // Tells the client that held the pane's clipboard request that it is withdrawn; the client being gone
    // withdraws it too.
    void sendCancellation(ClientSession* client, const control::Clipboard::Cancellation& cancellation, control::Clipboard& clipboard) {
      if (client == nullptr || client->generation != cancellation.route.generation || client->connection.flags().closing) {
        clipboard.cancelled();
        return;
      }

      try {
        client->connection.send(CancelClipboardDesktop{cancellation.ticket});
        clipboard.cancelled();
      } catch (const ResponseQueueFull&) { // NOLINT(bugprone-empty-catch): the cancellation stays pending and is sent again on the next turn
      } catch (const std::bad_alloc&) {    // NOLINT(bugprone-empty-catch): the cancellation stays pending and is sent again on the next turn
      }
    }

    // Sends the routed client the pane's request, or once it is announced, the execution it settled on.
    void sendRequest(ClientSession& client, control::Clipboard& clipboard, const Pane& pane) {
      try {
        if (const auto request = clipboard.request(pane.id, pane.generation)) {
          client.connection.send(*request);
          clipboard.announced();
        } else {
          clipboard.expire(std::chrono::steady_clock::now());
          if (const auto execution = clipboard.execution()) {
            client.connection.send(*execution);
            clipboard.committed();
          }
        }
      } catch (const ResponseQueueFull&) { // NOLINT(bugprone-empty-catch): the owned request survives queue pressure until its deadline
      } catch (const std::bad_alloc&) {    // NOLINT(bugprone-empty-catch): the deadline also bounds retries under the runtime memory budget
      }
    }

  }

  bool Clipboard::eligible(const ClientSession& client, PaneRef<const TerminalBody> pane) noexcept {
    const auto* attachment = client.attachment(pane.core.id);

    return !pane.core.close_requested && !pane.core.output_closed && client.role == ClientRole::interactive && !client.connection.flags().closing && attachment != nullptr && attachment->desktop && attachment->desktop->pane_generation == pane.core.generation && attachment->desktop->visible && attachment->desktop->clipboard;
  }

  void Clipboard::configure(const Clients& clients, PaneRef<TerminalBody> pane) {
    ds::Array<control::ClipboardRoute, control::ClipboardGrants::capacity> routes;
    std::size_t count = 0;
    const ClientSession* preferred = nullptr;

    for (const auto* client : clients.items()) {
      if (client == nullptr || !eligible(*client, pane)) {
        continue;
      }

      if (count == routes.size()) {
        break;
      }

      routes.atMut(count++) = {.client = client->id, .generation = client->generation};
      if (preferred == nullptr || precedes(*client, *preferred, pane.core.id)) {
        preferred = client;
      }
    }

    pane.body.terminal.clipboardControl().routes(std::span{routes}.first(count), preferred != nullptr ? ds::Option{control::ClipboardRoute{.client = preferred->id, .generation = preferred->generation}} : ds::none);
  }

  bool Clipboard::advance(Clients& clients, PaneRef<TerminalBody> pane, std::chrono::steady_clock::time_point now) {
    auto& clipboard = pane.body.terminal.clipboardControl();

    clipboard.expire(now);
    if (const auto cancellation = clipboard.cancellation()) {
      sendCancellation(clients.find(cancellation->route.client), *cancellation, clipboard);
    }

    const auto route = clipboard.route();
    if (route) {
      auto* client = clients.find(route->client);
      if (client == nullptr || client->generation != route->generation || !eligible(*client, pane)) {
        configure(clients, pane);
      } else {
        sendRequest(*client, pane.body.terminal.clipboardControl(), pane.core);
      }
    }

    // Reached again: configuring the pane may have borrowed it whole.
    if (pane.body.terminal.clipboardControl().hasReply()) {
      pane.body.resumeControl();
      return true;
    }

    return false;
  }

  tbc::val_a<ds::Option<PaneRef<TerminalBody>>> Clipboard::complete(tbc::mut_a<PaneStore> panes, ClientSession& sender, const CompleteClipboardDesktop& completion) {
    auto pane = asTerminal(findPane(panes, {.id = completion.ticket.pane_id, .generation = completion.ticket.pane_generation}));
    if (!pane || sender.generation != completion.ticket.client_generation || !eligible(sender, *pane)) {
      return ds::none;
    }

    pane.getMut().body.terminal.clipboardControl().expire(std::chrono::steady_clock::now());
    if (!pane.getMut().body.terminal.clipboardControl().complete({.client = sender.id, .generation = sender.generation}, completion)) {
      return ds::none;
    }

    pane.getMut().body.resumeControl();
    return *pane;
  }

  void Clipboard::advance(Clients& clients, PaneRef<NvimBody> pane, std::chrono::steady_clock::time_point now) {
    auto& clipboard = pane.body.clipboard;
    auto* driver = clients.find(pane.body.driver);
    ds::Option<control::ClipboardRoute> route;

    if (driver != nullptr && driver->role == ClientRole::interactive && !driver->connection.flags().closing && driver->attachment(pane.core.id) != nullptr && !pane.core.close_requested) {
      route = control::ClipboardRoute{.client = driver->id, .generation = driver->generation};
    }

    // A driver that left, or another one, withdraws what was asked of the one before.
    clipboard.routes(route ? std::span{&*route, 1} : std::span<const control::ClipboardRoute>{}, route);
    clipboard.expire(now);
    if (const auto cancellation = clipboard.cancellation()) {
      sendCancellation(clients.find(cancellation->route.client), *cancellation, clipboard);
    }

    if (driver != nullptr && route && clipboard.route()) {
      sendRequest(*driver, clipboard, pane.core);
    }
  }

  bool Clipboard::completeEditor(tbc::mut_a<PaneStore> panes, ClientSession& sender, const CompleteClipboardDesktop& completion) {
    auto pane = asNvim(findPane(panes, {.id = completion.ticket.pane_id, .generation = completion.ticket.pane_generation}));
    if (!pane || sender.generation != completion.ticket.client_generation || sender.id != pane.getMut().body.driver) {
      return false;
    }

    auto& clipboard = pane.getMut().body.clipboard;

    clipboard.expire(std::chrono::steady_clock::now());
    return clipboard.complete({.client = sender.id, .generation = sender.generation}, completion);
  }

  bool Clipboard::precedes(const ClientSession& candidate, const ClientSession& current, std::uint64_t pane) noexcept {
    // Both clients passed eligible, so both attach to the pane with a desktop.
    const auto* const candidate_attachment = candidate.attachment(pane);
    const auto* const current_attachment = current.attachment(pane);
    const bool candidate_focus = candidate_attachment != nullptr && candidate_attachment->desktop && candidate_attachment->desktop->focused;
    const bool current_focus = current_attachment != nullptr && current_attachment->desktop && current_attachment->desktop->focused;
    if (candidate_focus != current_focus) {
      return candidate_focus;
    }

    const auto candidate_input = candidate.last_input_pane == pane ? candidate.last_input_sequence : 0;
    const auto current_input = current.last_input_pane == pane ? current.last_input_sequence : 0;

    return candidate_input != current_input ? candidate_input > current_input : candidate.id < current.id;
  }

  HostClipboardReader::Result HostClipboardReader::observe(const Request& /*request*/) noexcept {
    return telar::clipboard::read(runtime_clipboard_max_bytes);
  }

  void HostClipboardReader::stop() noexcept {}

}
