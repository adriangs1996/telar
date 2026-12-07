export module telar.runtime.resources.clipboard.copy;

import telar.runtime.dispatch;
import telar.wire.clipboard;

export namespace telar::runtime::resources::clipboard {

  // Copies a pane's selection.
  struct Copy {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::CopySelection>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
