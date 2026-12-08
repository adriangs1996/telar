module telar.runtime.resources.workspaces.stream_snapshots;

import telar.runtime.resources.workspaces;

namespace telar::runtime::resources::workspaces {

  void StreamSnapshots::run(RuntimeModel& model, resources::Clients& clients, state::memory::ClientSession& client, const telar::RequestTabSnapshot& request) {
    resources::Workspaces::sendTabSnapshot(model, clients.sessions(), client.id, request);
  }

  void StreamSnapshots::run(RuntimeModel& model, resources::Clients& /*clients*/, state::memory::ClientSession& client, const telar::RequestWorkspaceSnapshot& request) {
    resources::Workspaces::sendWorkspaceSnapshot(model, client, request);
  }

}
