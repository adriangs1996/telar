export module telar.runtime.resources.editor.answer_prompts;

import telar.runtime.dispatch;
import telar.wire.nvim;

export namespace telar::runtime::resources::editor {

  // Answers an editor's menus and prompts.
  struct AnswerPrompts {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::NvimMenuSelect, telar::NvimPromptReply>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
