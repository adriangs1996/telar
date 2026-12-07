export module telar.runtime.resources.editor.open;

import telar.runtime.dispatch;
import telar.wire.nvim;

export namespace telar::runtime::resources::editor {

  // Opens an editor pane, and a file in it.
  struct Open {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::CreateNvimPane, telar::NvimOpen>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
