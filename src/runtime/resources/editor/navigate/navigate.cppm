export module telar.runtime.resources.editor.navigate;

import telar.runtime.dispatch;
import telar.wire.nvim;

export namespace telar::runtime::resources::editor {

  // Moves an editor pane to another place of its files.
  struct Navigate {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::NvimNavigate>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
