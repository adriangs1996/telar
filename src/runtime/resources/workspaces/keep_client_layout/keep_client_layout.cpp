module telar.runtime.resources.workspaces.keep_client_layout;

namespace telar::runtime::resources::workspaces {

  void KeepClientLayout::run(ClientLayouts& layouts, const RuntimeModel& model, const state::memory::ClientSession& client, const telar::UpdateClientLayout& request) {
    layouts.retain(model, client.identity, request);
  }

}
