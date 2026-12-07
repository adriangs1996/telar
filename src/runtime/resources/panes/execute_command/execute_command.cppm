export module telar.runtime.resources.panes.execute_command;

import telar.runtime.dispatch;
import telar.wire.execution;
import telar.runtime.resources.panes.executions;

export namespace telar::runtime::resources::panes {

  // Runs a command beside the panes, its pipes relayed to the client.
  struct ExecuteCommand {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ExecutionRequest>>, dispatch::OnReadable<ExecutionOutput>, dispatch::OnReadable<ExecutionError>, dispatch::OnReadable<ExecutionInput>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
