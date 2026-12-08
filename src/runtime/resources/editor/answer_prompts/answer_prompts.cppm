export module telar.runtime.resources.editor.answer_prompts;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.nvim.editor;
import telar.runtime.resources.panes;
import telar.runtime.state.memory.clients;
import telar.wire.nvim;
import telar.wire.vocabulary;

export namespace telar::runtime::resources::editor {

  // Answers an editor's menus and prompts.
  struct AnswerPrompts {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::NvimMenuSelect, telar::NvimPromptReply>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::panes::Editors>>, dispatch::RequestingClient<state::memory::ClientSession>>;

    template <typename Editors>
    [[tbc::generic]] inline static void run(Editors& editors, const state::memory::ClientSession& client, const telar::NvimMenuSelect& request) {
      editors.request(client, request.pane_id, [&](NvimEditor& editor) {
        return editor.selectMenu(request.item, request.accept);
      });
    }

    template <typename Editors>
    [[tbc::generic]] inline static void run(Editors& editors, const state::memory::ClientSession& client, const telar::NvimPromptReply& request) {
      editors.request(client, request.pane_id, [&](NvimEditor& editor) {
        return editor.answer({.id = request.prompt_id, .accepted = request.accepted, .index = request.index, .text = request.text});
      });
    }
  };

}
