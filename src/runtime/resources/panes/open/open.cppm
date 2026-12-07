export module telar.runtime.resources.panes.open;

import telar.runtime.dispatch;
import telar.wire.pane_io;

export namespace telar::runtime::resources::panes {

  // Opens a terminal pane.
  struct Open {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::OpenPane, telar::CreatePane>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
