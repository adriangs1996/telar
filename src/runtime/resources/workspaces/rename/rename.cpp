module telar.runtime.resources.workspaces.rename;

namespace telar::runtime::resources::workspaces {

  void Rename::run(resources::Workspaces& workspaces, RuntimeModel& model, state::memory::ClientSession& client, const telar::RenameWorkspace& request) {
    workspaces.renameWorkspace(model, client, request);
  }

}
