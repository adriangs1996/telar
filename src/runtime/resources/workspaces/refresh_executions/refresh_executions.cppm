export module telar.runtime.resources.workspaces.refresh_executions;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.workspaces.executions;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Notes the executions that finished; while one runs, the loop comes back sooner.
  struct RefreshExecutions {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::refresh>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::workspaces::Executions>>, dispatch::Writes<RuntimeModel>>;

    // How soon the loop comes back while an execution runs.
    static constexpr std::chrono::milliseconds execution_wait{10};

    template <typename Executions>
    [[tbc::generic]] inline static std::chrono::nanoseconds run(Executions& executions, RuntimeModel& model, std::chrono::steady_clock::time_point now) {
      static_cast<void>(now);
      return executions.refresh(model) ? std::chrono::nanoseconds{execution_wait} : std::chrono::nanoseconds::max();
    }
  };

}
