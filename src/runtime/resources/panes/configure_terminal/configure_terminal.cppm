export module telar.runtime.resources.panes.configure_terminal;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.pane_io;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::panes {

  // Configures a pane's terminal: its colors and the desktop it reports, and reads its theme in the
  // colors of the client that holds its workspace's geometry.
  struct ConfigureTerminal {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ConfigureTerminalColors, dispatch::Control<telar::ReadPaneTheme>, telar::ConfigurePaneDesktop>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Writes<state::memory::Panes>, dispatch::Reads<WorkspaceStore>, dispatch::Calls<resources::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    // The colors of the client that holds a workspace's geometry paint its panes. A change of only
    // the editor colors leaves the terminals alone: applying colors repaints a pane whole.
    template <typename Resource>
    [[tbc::generic]] inline static void run(Resource& resource, state::memory::Panes& panes, const WorkspaceStore& workspaces, resources::Clients clients, const state::memory::ClientSession& requester, const telar::ConfigureTerminalColors& request) {
      auto& client = *clients.find(requester.id);
      const bool repaint = !client.colors.sameTerminalColors(request);

      client.colors = request;
      // An editor shows the syntax and chrome colors too, which a terminal does not.
      for (auto* stored : panes.items()) {
        auto editor = asNvim(stored);
        const auto* workspace = !editor ? nullptr : workspaces.find(editor->core.location.workspace.id);
        if (workspace != nullptr && workspace->geometry_client == client.id && !editor.getMut().core.close_requested && editor.getMut().body.editor.theme(request)) {
          resource.flushEditor(*editor);
        }
      }

      if (!repaint) {
        return;
      }

      for (auto* stored : panes.items()) {
        auto pane = asTerminal(stored);
        const auto* workspace = !pane ? nullptr : workspaces.find(pane->core.location.workspace.id);
        if (workspace != nullptr && workspace->geometry_client == client.id && !pane->core.desktop_theme) {
          pane.getMut().body.terminal.configureColors(request);
          resource.flushInput(*pane);
        }
      }
    }

    template <typename Resource>
    [[tbc::generic]] inline static void run(Resource& /*resource*/, state::memory::Panes& panes, const WorkspaceStore& workspaces, resources::Clients clients, state::memory::ClientSession& requester, const telar::ReadPaneTheme& request) {
      const auto* pane = findPane(std::as_const(panes), {.id = request.pane_id, .generation = request.pane_generation});
      const auto* owner_colors = pane == nullptr ? nullptr : telar::runtime::ownerColors(workspaces, clients.table(), pane->location.workspace.id);

      requester.connection.send(Resource::readTheme(panes, owner_colors, request));
    }

    // What the client's view of the pane reports: whether it shows it, has it focused, and its
    // theme.
    template <typename Resource>
    [[tbc::generic]] inline static void run(Resource& resource, state::memory::Panes& panes, const WorkspaceStore& workspaces, resources::Clients clients, const state::memory::ClientSession& requester, const telar::ConfigurePaneDesktop& request) {
      const auto pane = telar::runtime::requireTerminalGeneration(panes, request.pane_id, request.pane_generation).core.id;
      auto* client = clients.find(requester.id);
      auto* attachment = client == nullptr ? nullptr : client->attachmentMut(pane);
      if (client == nullptr || attachment == nullptr || client->connection.flags().closing) {
        throw RequestError{FailureCode::invalid_request, "Desktop state requires a live pane attachment"};
      }

      if (attachment->desktop == request) {
        return;
      }

      attachment->desktop = request;
      Resource::refreshDesktop(panes, workspaces, clients.table(), pane);
      resource.flushInput(telar::runtime::requireTerminal(panes, pane));
    }
  };

}
