export module telar.runtime.resources.workspaces.read_execution;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.workspaces.executions;

export namespace telar::runtime::resources::workspaces {

  // Reads what an execution printed on its output or its errors, or writes what waits for its
  // input.
  struct ReadExecution {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<ExecutionOutput>, dispatch::OnReadable<ExecutionError>, dispatch::OnReadable<ExecutionInput>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::workspaces::Executions>>>;

    template <typename Executions, typename Source>
    [[tbc::generic]] inline static void run(Executions& executions, Source /*source*/, std::uint64_t execution, const Event& event) {
      executions.template event<Source>(execution, event);
    }
  };

}
