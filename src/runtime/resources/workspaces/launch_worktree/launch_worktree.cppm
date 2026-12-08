export module telar.runtime.resources.workspaces.launch_worktree;

import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes;
import telar.runtime.resources.workspaces;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.resources.worktrees;
import telar.wire.worktrees;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Opens a worktree's workspace with a tab that runs a program in it, and closes it when the
  // worktree is forgotten. The worktree's record changes through resources::worktrees::Checkouts.
  struct LaunchWorktree {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::LaunchWorktree>, dispatch::Control<telar::ForgetWorktree>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Workspaces>, dispatch::Writes<RuntimeModel>, dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Calls<resources::Clients>, dispatch::Calls<worktrees::Checkouts>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& workspaces, RuntimeModel& model, Panes& panes, resources::Clients& clients, worktrees::Checkouts& checkouts, const state::memory::ClientSession& client, const telar::LaunchWorktree& request) {
      workspaces.launchWorktree(model, panes, clients.sessions(), checkouts, client.id, request);
    }

    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& /*workspaces*/, RuntimeModel& model, Panes& /*panes*/, resources::Clients& clients, worktrees::Checkouts& checkouts, const state::memory::ClientSession& client, const telar::ForgetWorktree& request) {
      resources::Workspaces::forgetWorktree(model, clients.sessions(), checkouts, client.id, request);
    }
  };

}
