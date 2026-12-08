export module telar.runtime.resources.workspaces.collect_git;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.workspaces.git;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Keeps what the worker read of the workspaces' repositories.
  struct CollectGit {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<GitRead>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::workspaces::Git>>, dispatch::Writes<RuntimeModel>>;

    template <typename Git>
    [[tbc::generic]] inline static void run(Git& git, RuntimeModel& model, GitRead /*source*/, std::uint64_t /*identity*/, const Event& /*event*/) {
      git.collect(model, std::chrono::steady_clock::now());
    }
  };

}
