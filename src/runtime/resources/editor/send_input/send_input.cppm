export module telar.runtime.resources.editor.send_input;

import telar.runtime.dispatch;
import telar.wire.nvim;

export namespace telar::runtime::resources::editor {

  // Sends an editor pane a person's keys, paste, mouse and focus.
  struct SendInput {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::NvimInput, telar::NvimPaste, telar::NvimMouse, telar::NvimFocus>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
