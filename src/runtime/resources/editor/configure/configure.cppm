export module telar.runtime.resources.editor.configure;

import telar.runtime.dispatch;
import telar.wire.nvim;

export namespace telar::runtime::resources::editor {

  // Configures the editor panes.
  struct Configure {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::NvimConfiguration>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
