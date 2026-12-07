export module telar.runtime.resources.worktrees.list;

import telar.runtime.dispatch;
import telar.wire.files;

export namespace telar::runtime::resources::worktrees {

  // Lists the worktrees.
  struct List {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::QueryWorktrees>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
  };

}
