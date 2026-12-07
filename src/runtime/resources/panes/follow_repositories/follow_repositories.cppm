export module telar.runtime.resources.panes.follow_repositories;

import std;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.terminal.shell_integration.git_context;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::panes {

  // Keeps the repository the worker read where a pane's shell is: the branch the commands it runs
  // from now carry into the history.
  struct FollowRepositories {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<RepositoryRead>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<ShellGitService>, dispatch::Writes<state::memory::Panes>>;

    static void run(ShellGitService& shell_git, state::memory::Panes& panes, RepositoryRead /*source*/, std::uint64_t /*identity*/, const Event& /*event*/);
  };

}
