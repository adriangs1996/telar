export module telar.runtime.resources.history.query_workspaces;

import telar.runtime.dispatch;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Lists the workspaces the history has commands of.
  struct QueryWorkspaces {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::QueryHistoryWorkspaces>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
  };

}
