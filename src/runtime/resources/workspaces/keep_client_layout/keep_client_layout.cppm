export module telar.runtime.resources.workspaces.keep_client_layout;

import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.layout;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Keeps a window's layout of the workspaces.
  struct KeepClientLayout {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::UpdateClientLayout>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<ClientLayouts>, dispatch::Reads<RuntimeModel>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(ClientLayouts& layouts, const RuntimeModel& model, const state::memory::ClientSession& client, const telar::UpdateClientLayout& request);
  };

}
