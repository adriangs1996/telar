module telar.runtime.resources.workspaces.close_pane;

import telar.runtime.resources.workspaces;

namespace telar::runtime::resources::workspaces {

  void ClosePane::run(RuntimeModel& model, const state::memory::ClientSession& client, const telar::ClosePane& request) {
    resources::Workspaces::closePane(model, client, request);
  }

}
