export module telar.runtime.resources.worktrees.add;

import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.worktrees;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::worktrees {

  // Registers a worktree made outside telar.
  struct Add {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::RegisterWorktree>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<runtime::Worktrees>, dispatch::Reads<WorkspaceStore>, dispatch::Reads<PaneStore>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(runtime::Worktrees& worktrees, const WorkspaceStore& workspaces, const PaneStore& panes, state::memory::ClientSession& client, const telar::RegisterWorktree& request);
  };

}
