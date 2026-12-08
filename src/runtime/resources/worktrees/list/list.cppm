export module telar.runtime.resources.worktrees.list;

import telar.runtime.dispatch;
import telar.runtime.resources.files;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.base.memory.allocators;
import telar.wire.files;

export namespace telar::runtime::resources::worktrees {

  // Lists the worktrees.
  struct List {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::QueryWorktrees>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
    using Access = dispatch::Access<dispatch::Calls<resources::Files>>;

    template <WorktreeListing Repositories>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Repositories& files, const telar::QueryWorktrees& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
      return files.listWorktrees(request, reply, context);
    }
  };

}
