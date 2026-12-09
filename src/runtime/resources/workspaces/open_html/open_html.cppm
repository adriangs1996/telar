export module telar.runtime.resources.workspaces.open_html;

import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.panes;
import telar.runtime.resources.workspaces;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.html;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Opens a pane that shows an HTML document beside a tab's panes.
  struct OpenHtml {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::CreateHtmlPane>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<resources::Workspaces>, dispatch::Writes<RuntimeModel>, dispatch::Calls<dispatch::Of<resources::Panes>>, dispatch::Calls<resources::Clients>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Panes>
    [[tbc::generic]] inline static void run(resources::Workspaces& workspaces, RuntimeModel& model, Panes& panes, resources::Clients& clients, const state::memory::ClientSession& client, const telar::CreateHtmlPane& request) {
      workspaces.createHtml(model, panes, clients.sessions(), client.id, request);
    }
  };

}
