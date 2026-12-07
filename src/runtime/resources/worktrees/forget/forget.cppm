export module telar.runtime.resources.worktrees.forget;

import telar.runtime.dispatch;
import telar.wire.worktrees;

export namespace telar::runtime::resources::worktrees {

  // Forgets a worktree.
  struct Forget {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ForgetWorktree>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
