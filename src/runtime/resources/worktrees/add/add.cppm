export module telar.runtime.resources.worktrees.add;

import telar.runtime.dispatch;
import telar.wire.worktrees;

export namespace telar::runtime::resources::worktrees {

  // Registers a worktree made outside telar.
  struct Add {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::RegisterWorktree>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
