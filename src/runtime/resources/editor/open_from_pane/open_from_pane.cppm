export module telar.runtime.resources.editor.open_from_pane;

import telar.runtime.dispatch;
import telar.wire.editor;

export namespace telar::runtime::resources::editor {

  // Opens in an editor beside a pane what the pane points at.
  struct OpenFromPane {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::OpenEditor>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
  };

}
