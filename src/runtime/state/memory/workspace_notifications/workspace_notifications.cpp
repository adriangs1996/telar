module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

module telar.runtime.state.memory.workspace_notifications;

import std;
import telar.platform.net;
import telar.wire.layout;
import telar.base.ds;

namespace telar::runtime::state::memory {

  void notifyWorkspaceObservers(Clients& clients, std::uint64_t workspace, std::uint64_t origin, ds::Option<std::uint64_t> previous) noexcept { // NOLINT(misc-const-correctness): the clients are written through the store's slots, a mutation tbc sees through the store
    for (auto* client : clients.items()) {
      if (client != nullptr && client->id != origin && client->connection.flags().negotiated && !client->connection.flags().closing && client->workspace == workspace) {
        client->workspace_resync = ResyncRequired{.workspace = {.id = workspace}, .previous_workspace = previous};
      }
    }
  }

  ds::Option<std::uint64_t> previousWorkspace(const WorkspaceStore& workspaces, std::uint64_t identity) noexcept {
    const auto items = workspaces.items();

    for (std::size_t index = 0; index < items.size(); ++index) {
      if (const auto* const item = items[index]; item == nullptr || item->id != identity) {
        continue;
      }

      for (std::size_t offset = 1; offset < items.size(); ++offset) {
        const auto* previous = items[(index + items.size() - offset) % items.size()];
        if (previous != nullptr) {
          return previous->id;
        }
      }

      break;
    }

    return ds::none;
  }

}
