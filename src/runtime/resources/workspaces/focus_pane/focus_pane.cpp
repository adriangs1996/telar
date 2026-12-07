module telar.runtime.resources.workspaces.focus_pane;

namespace telar::runtime::resources::workspaces {

  void FocusPane::run(const PaneStore& panes, resources::Clients& clients, const state::memory::ClientSession& client, const telar::RequestPaneFocus& request) {
    resources::Clients::requestFocus(panes, clients.sessions(), client.id, request);
  }

  void FocusPane::run(const PaneStore& /*panes*/, resources::Clients& clients, const state::memory::ClientSession& client, const telar::CompletePaneFocus& completion) {
    resources::Clients::completeFocus(clients.sessions(), client.id, completion);
  }

}
