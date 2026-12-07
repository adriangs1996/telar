export module telar.runtime.resources.editor.open;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.nvim.editor;
import telar.runtime.resources.editor.opening;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.clients;
import telar.wire.nvim;
import telar.wire.vocabulary;

export namespace telar::runtime::resources::editor {

  // Opens an editor pane, and a file in it. A new pane's Neovim is prepared on the editor's
  // worker (Prepare), behind the configurations taken before it; the request is kept until the
  // worker hands it back, and the pane is then placed in its workspace by the runtime, until the
  // workspaces' interface does it.
  struct Open {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::CreateNvimPane, telar::NvimOpen>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::Writes<Opening>, dispatch::Passes<telar::CreateNvimPane>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Editors, typename Pass>
    [[tbc::generic]] inline static void run(Editors& /*editors*/, Opening& opening, Pass& pass, const state::memory::ClientSession& client, const telar::CreateNvimPane& request) {
      opening.keep(client.id, request);
      try {
        pass(client, request);
      } catch (...) {
        static_cast<void>(opening.take(client.id, request.request_id));
        throw;
      }
    }

    template <typename Editors, typename Pass>
    [[tbc::generic]] inline static void run(Editors& editors, Opening& /*opening*/, Pass& /*pass*/, const state::memory::ClientSession& client, const telar::NvimOpen& request) {
      editors.request(client, request.pane_id, [&](NvimEditor& editor) {
        return editor.open({.path = request.path, .line = request.line, .column = request.column, .in = request.in});
      });
    }
  };

}
