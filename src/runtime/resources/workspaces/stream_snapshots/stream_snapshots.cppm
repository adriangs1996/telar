export module telar.runtime.resources.workspaces.stream_snapshots;

import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.layout;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Sends a client the snapshot of a tab or a workspace.
  struct StreamSnapshots {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::RequestTabSnapshot, telar::RequestWorkspaceSnapshot>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<RuntimeModel>, dispatch::Calls<resources::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(RuntimeModel& model, resources::Clients& clients, state::memory::ClientSession& client, const telar::RequestTabSnapshot& request);

    static void run(RuntimeModel& model, resources::Clients& clients, state::memory::ClientSession& client, const telar::RequestWorkspaceSnapshot& request);
  };

}
