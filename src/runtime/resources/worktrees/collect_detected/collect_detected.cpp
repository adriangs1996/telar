module telar.runtime.resources.worktrees.collect_detected;

namespace telar::runtime::resources::worktrees {

  void CollectDetected::run(resources::Worktrees& detection, runtime::Worktrees& worktrees, const PaneStore& panes, WorktreesDetected /*source*/, std::uint64_t /*identity*/, const Event& /*event*/) {
    detection.collectDetected(worktrees, panes);
  }

}
