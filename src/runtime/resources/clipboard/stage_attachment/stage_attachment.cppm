export module telar.runtime.resources.clipboard.stage_attachment;

import telar.runtime.dispatch;
import telar.wire.clipboard;

export namespace telar::runtime::resources::clipboard {

  // Stages a file a client attaches, for a pane to paste.
  struct StageAttachment {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::StageAttachment>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
