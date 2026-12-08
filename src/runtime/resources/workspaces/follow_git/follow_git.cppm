export module telar.runtime.resources.workspaces.follow_git;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.workspaces.git;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Asks the worker for the workspaces' repositories that may have changed.
  struct FollowGit {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::settle>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::workspaces::Git>>, dispatch::Writes<RuntimeModel>>;

    template <typename Git>
    [[tbc::generic]] inline static std::chrono::nanoseconds run(Git& git, RuntimeModel& model, std::chrono::steady_clock::time_point now) {
      return git.tick(model, now);
    }
  };

}
