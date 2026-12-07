export module telar.runtime.resources.worktrees.launch;

import telar.runtime.dispatch;
import telar.wire.worktrees;

export namespace telar::runtime::resources::worktrees {

  // Launches a worktree and its workspace.
  struct Launch {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::LaunchWorktree>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
