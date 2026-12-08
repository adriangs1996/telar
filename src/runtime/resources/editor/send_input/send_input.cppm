export module telar.runtime.resources.editor.send_input;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.nvim.editor;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.clients;
import telar.wire.nvim;
import telar.wire.vocabulary;

export namespace telar::runtime::resources::editor {

  // Sends an editor pane a person's keys, paste, mouse and focus.
  struct SendInput {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::NvimInput, telar::NvimPaste, telar::NvimMouse, telar::NvimFocus>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Editors>
    [[tbc::generic]] inline static void run(Editors& editors, const state::memory::ClientSession& client, const telar::NvimInput& request) {
      editors.request(client, request.pane_id, [&](NvimEditor& editor) {
        return editor.input(textView(request.keys));
      });
    }

    template <typename Editors>
    [[tbc::generic]] inline static void run(Editors& editors, const state::memory::ClientSession& client, const telar::NvimPaste& request) {
      editors.request(client, request.pane_id, [&](NvimEditor& editor) {
        return editor.paste(textView(request.text));
      });
    }

    template <typename Editors>
    [[tbc::generic]] inline static void run(Editors& editors, const state::memory::ClientSession& client, const telar::NvimMouse& request) {
      editors.request(client, request.pane_id, [&](NvimEditor& editor) {
        return editor.mouse(request);
      });
    }

    template <typename Editors>
    [[tbc::generic]] inline static void run(Editors& editors, const state::memory::ClientSession& client, const telar::NvimFocus& request) {
      editors.request(client, request.pane_id, [&](NvimEditor& editor) {
        editor.focus(request.focused);
        return true;
      });
    }
  };

}
