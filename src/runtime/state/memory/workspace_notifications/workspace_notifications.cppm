module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.state.memory.workspace_notifications;

import std;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.transport.connection;
import telar.wire.vocabulary;
import telar.base.ds;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: runtime/workspace_notifications.cppm
export {
  namespace telar::runtime::state::memory {

    void notifyWorkspaceObservers(Clients& clients, std::uint64_t workspace, std::uint64_t origin, ds::Option<std::uint64_t> previous = {}) noexcept;

    ds::Option<std::uint64_t> previousWorkspace(const WorkspaceStore& workspaces, std::uint64_t identity) noexcept;

  }
}
