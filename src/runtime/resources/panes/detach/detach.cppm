export module telar.runtime.resources.panes.detach;

import telar.runtime.dispatch;
import telar.wire.pane_io;

export namespace telar::runtime::resources::panes {

  // Lets a client stop following a pane.
  struct Detach {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::DetachPane>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
