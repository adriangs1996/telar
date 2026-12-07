export module telar.runtime.resources.editor.navigate;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.nvim.editor;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.clients;
import telar.wire.nvim;
import telar.wire.vocabulary;

export namespace telar::runtime::resources::editor {

  // Moves an editor pane to another place of its files.
  struct Navigate {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::NvimNavigate>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Editors>
    [[tbc::generic]] inline static void run(Editors& editors, const state::memory::ClientSession& client, const telar::NvimNavigate& request) {
      editors.request(client, request.pane_id, [&](NvimEditor& editor) {
        return editor.navigate(request.direction);
      });
    }
  };

}
