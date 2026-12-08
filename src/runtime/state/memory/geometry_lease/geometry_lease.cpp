module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

module telar.runtime.state.memory.geometry_lease;

import std;
import telar.runtime.state.memory.workspace_notifications;
import telar.runtime.diagnostics.line;

namespace telar::runtime {
  using namespace state::memory;
}

namespace telar::runtime::state::memory {

  bool acquireGeometry(PaneStore& panes, [[maybe_unused]] diagnostics::RuntimeCounters& metrics, const ClientSession& client, Workspace& workspace) { // NOLINT(misc-const-correctness): the panes are written through the store's slots, a mutation tbc sees through the store
    if (workspace.geometry_client) {
      TELAR_DIAGNOSTIC(diagnostics::accumulate(metrics.geometry_rejections, static_cast<std::uint64_t>(*workspace.geometry_client != client.id)));
      return *workspace.geometry_client == client.id;
    }

    workspace.geometry_client = client.id;
    for (auto* stored : panes.items()) {
      // An editor takes the theme as its colorscheme; what it queues is written with its next input.
      if (auto editor = asNvim(stored); editor && editor->core.location.workspace.id == workspace.id && !editor->core.close_requested) {
        editor.getMut().body.editor.theme(client.colors);
        continue;
      }

      auto pane = asTerminal(stored);
      if (pane && pane->core.location.workspace.id == workspace.id) {
        if (!pane->core.desktop_theme) {
          pane.getMut().body.terminal.configureColors(client.colors);
          pane.getMut().body.resumeControl();
        }
      }
    }

    return true;
  }

  void releaseGeometry(Clients& clients, std::uint64_t client, Workspace& workspace) noexcept {
    if (workspace.geometry_client == client) {
      workspace.geometry_client.reset();
      notifyWorkspaceObservers(clients, workspace.id, client);
    }
  }

  void releaseAllGeometry(WorkspaceStore& workspaces, Clients& clients, std::uint64_t client) noexcept { // NOLINT(misc-const-correctness): the workspaces are written through the store's slots, a mutation tbc sees through the store
    for (auto* workspace : workspaces.items()) {
      if (workspace != nullptr) {
        releaseGeometry(clients, client, *workspace);
      }
    }
  }

}
