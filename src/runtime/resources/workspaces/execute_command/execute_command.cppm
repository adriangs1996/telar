export module telar.runtime.resources.workspaces.execute_command;

import telar.runtime.dispatch;
import telar.runtime.resources.workspaces.executions;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.execution;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Runs a command beside the panes, its pipes relayed to the client; one without a workspace
  // runs in the administration workspace, which it opens.
  struct ExecuteCommand {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ExecutionRequest>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::workspaces::Executions>>, dispatch::Writes<RuntimeModel>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Executions>
    [[tbc::generic]] inline static void run(Executions& executions, RuntimeModel& model, state::memory::ClientSession& client, const telar::ExecutionRequest& request) {
      executions.request(model, client, request);
    }
  };

}
