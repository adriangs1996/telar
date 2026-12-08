module telar.runtime.resources.files;

import std;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.wire.files;
import telar.wire.vocabulary;
import telar.base.memory.allocators;

namespace telar::runtime::resources {

  Files::Files(ConcurrentMemory& memory)
      : directory_(memory),
        content_(memory),
        repository_(memory),
        changer_(memory),
        touches_(memory) {}

  files::Touches& Files::touches() noexcept {
    return touches_;
  }

  dispatch::DiskResult<> Files::listWorktrees(const QueryWorktrees& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    return repository_.worktrees(request, context.cancellation(), reply);
  }

}
