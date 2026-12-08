export module telar.runtime.resources.workspaces.rename;

import telar.runtime.dispatch;
import telar.runtime.resources.workspaces;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.layout;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Renames a workspace.
  struct Rename {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::RenameWorkspace>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Workspaces>, dispatch::Writes<RuntimeModel>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(resources::Workspaces& workspaces, RuntimeModel& model, state::memory::ClientSession& client, const telar::RenameWorkspace& request);
  };

}
