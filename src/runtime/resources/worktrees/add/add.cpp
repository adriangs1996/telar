module telar.runtime.resources.worktrees.add;

import telar.runtime.transport.connection;
import telar.wire.vocabulary;

namespace telar::runtime::resources::worktrees {

  void Add::run(runtime::Worktrees& worktrees, const WorkspaceStore& workspaces, const PaneStore& panes, state::memory::ClientSession& client, const telar::RegisterWorktree& request) {
    if (workspaces.find(request.source) == nullptr) {
      throw RequestError{FailureCode::workspace_not_found, "Workspace does not exist"};
    }

    if (request.created_by) {
      const auto* pane = findPane(panes, {.id = *request.created_by, .generation = client.verified_generation});
      if (pane == nullptr || pane->exit_status || !verifiedFor(client, *pane)) {
        throw RequestError{FailureCode::foreign_process, "Only a process inside the pane may register for it"};
      }
    }

    client.connection.send(worktrees.registerEntry(request));
  }

}
