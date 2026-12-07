module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.state.memory.geometry_lease;

import std;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.transport.connection;
import telar.wire.vocabulary;
import telar.runtime.host.stream_read_buffer;
import telar.runtime.diagnostics.runtime_counters;

namespace telar::runtime {
  using namespace state::memory;
}

// Interface: runtime/geometry_lease.cppm
export {
  namespace telar::runtime {

    // The panes of a workspace whose geometry a client takes follow that client's colors.
    bool acquireGeometry(PaneStore& panes, [[maybe_unused]] diagnostics::RuntimeCounters& metrics, const ClientSession& client, Workspace& workspace);

    void releaseGeometry(Clients& clients, std::uint64_t client, Workspace& workspace) noexcept;

    void releaseAllGeometry(WorkspaceStore& workspaces, Clients& clients, std::uint64_t client) noexcept;

  }
}
