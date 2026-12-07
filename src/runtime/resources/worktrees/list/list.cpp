module telar.runtime.resources.worktrees.list;

import std;

namespace telar::runtime::resources::worktrees {

  void List::run(resources::Files& files, const telar::QueryWorktrees& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    files.listWorktrees(request, reply, context);
  }

}
