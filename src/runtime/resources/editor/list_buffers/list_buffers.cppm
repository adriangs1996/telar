export module telar.runtime.resources.editor.list_buffers;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.nvim.editor;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.clients;
import telar.wire.nvim;
import telar.wire.vocabulary;

export namespace telar::runtime::resources::editor {

  // Lists and previews an editor's buffers.
  struct ListBuffers {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::NvimBuffers, telar::NvimList, telar::NvimPreview>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Editors>
    [[tbc::generic]] inline static void run(Editors& editors, const state::memory::ClientSession& client, const telar::NvimBuffers& request) {
      editors.queryBuffers(client, request);
    }

    template <typename Editors>
    [[tbc::generic]] inline static void run(Editors& editors, const state::memory::ClientSession& client, const telar::NvimList& request) {
      editors.request(client, request.pane_id, [&](NvimEditor& editor) {
        return editor.list(request.places);
      });
    }

    template <typename Editors>
    [[tbc::generic]] inline static void run(Editors& editors, const state::memory::ClientSession& client, const telar::NvimPreview& request) {
      editors.request(client, request.pane_id, [&](NvimEditor& editor) {
        return editor.preview({.path = request.path, .line = request.line, .column = request.match_column}, {.row = request.row, .column = request.column, .columns = request.columns, .rows = request.rows}, request.match_bytes);
      });
    }
  };

}
