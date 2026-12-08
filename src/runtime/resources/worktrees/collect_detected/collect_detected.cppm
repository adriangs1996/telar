export module telar.runtime.resources.worktrees.collect_detected;

import std;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.worktrees;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::worktrees {

  // Keeps the worktrees the worker found the panes in.
  struct CollectDetected {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<WorktreesDetected>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Worktrees>, dispatch::Writes<runtime::Worktrees>, dispatch::Reads<PaneStore>>;

    static void run(resources::Worktrees& detection, runtime::Worktrees& worktrees, const PaneStore& panes, WorktreesDetected /*source*/, std::uint64_t /*identity*/, const Event& /*event*/);
  };

}
