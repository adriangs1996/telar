export module telar.runtime.resources.clipboard.paste;

import telar.runtime.dispatch;
import telar.wire.clipboard;

export namespace telar::runtime::resources::clipboard {

  // Pastes into a pane, and finishes a paste the desktop answered.
  struct Paste {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::PastePaneClipboard, telar::CompleteClipboardDesktop>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
