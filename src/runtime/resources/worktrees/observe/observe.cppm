export module telar.runtime.resources.worktrees.observe;

import std;
import telar.tbc;
import telar.wire.vocabulary;
import telar.runtime.dispatch;
import telar.runtime.resources.worktrees;
import telar.runtime.resources.worktrees.git_probe;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::worktrees {

  // Keeps the worktrees in step with the panes: registers the checkouts panes entered, notes a
  // command that exited and a workspace that closed, and asks git of the one checked longest ago.
  struct Observe {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::settle>, dispatch::OnFinished<WorktreeProbeResult>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Worktrees>, dispatch::Writes<runtime::Worktrees>, dispatch::Reads<PaneStore>, dispatch::Reads<WorkspaceStore>, dispatch::Passes<WorktreeProbeRequest>>;

    template <typename Pass, typename Time>
    [[tbc::generic]] inline static void run(resources::Worktrees& resource, runtime::Worktrees& worktrees, const PaneStore& panes, const WorkspaceStore& workspaces, Pass& pass, Time /*now*/) {
      try {
        resource.detect(worktrees, panes);
      } catch (const std::bad_alloc&) { // NOLINT(bugprone-empty-catch): a detection that runs out of memory tries again on the next wake
      } catch (const RequestError&) {   // NOLINT(bugprone-empty-catch): a detection that runs out of capacity tries again on the next wake
      }

      resources::Worktrees::refresh(worktrees, panes, workspaces);
      resource.observe(worktrees, pass);
    }

    // What the workers found of a worktree they probed.
    template <typename Pass>
    [[tbc::generic]] inline static void run(resources::Worktrees& resource, runtime::Worktrees& worktrees, const PaneStore& /*panes*/, const WorkspaceStore& /*workspaces*/, Pass& /*pass*/, const WorktreeProbeResult& result) {
      resource.observed(worktrees, result);
    }
  };

}
