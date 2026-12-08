export module telar.runtime.resources.workspaces.change_tabs;

import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes;
import telar.runtime.resources.workspaces;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.layout;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Creates, renames, closes, moves, holds and launches a workspace's tabs.
  struct ChangeTabs {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::CreateTab, telar::RenameTab, telar::CloseTab, telar::MoveTab, telar::HoldTab, dispatch::Control<telar::LaunchTab>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Workspaces>, dispatch::Writes<RuntimeModel>, dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Calls<resources::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& workspaces, RuntimeModel& model, Panes& panes, resources::Clients& clients, const state::memory::ClientSession& client, const telar::CreateTab& request) {
      workspaces.createTab(model, panes, clients.sessions(), client.id, request);
    }

    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& workspaces, RuntimeModel& model, Panes& panes, resources::Clients& clients, const state::memory::ClientSession& client, const telar::HoldTab& request) {
      workspaces.holdTab(model, panes, clients.sessions(), client.id, request);
    }

    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& workspaces, RuntimeModel& model, Panes& panes, resources::Clients& clients, const state::memory::ClientSession& client, const telar::LaunchTab& request) {
      workspaces.launchTab(model, panes, clients.sessions(), client.id, request);
    }

    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& workspaces, RuntimeModel& model, Panes& /*panes*/, resources::Clients& /*clients*/, state::memory::ClientSession& client, const telar::RenameTab& request) {
      workspaces.renameTab(model, client, request);
    }

    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& workspaces, RuntimeModel& model, Panes& /*panes*/, resources::Clients& /*clients*/, state::memory::ClientSession& client, const telar::CloseTab& request) {
      workspaces.closeTab(model, client, request);
    }

    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& workspaces, RuntimeModel& model, Panes& /*panes*/, resources::Clients& /*clients*/, state::memory::ClientSession& client, const telar::MoveTab& request) {
      workspaces.moveTab(model, client, request);
    }
  };

}
