export module telar.runtime.resources.panes.resize;

import telar.runtime.dispatch;
import telar.wire.pane_io;

export namespace telar::runtime::resources::panes {

  // Resizes a pane and sets the rows a client shows of it.
  struct Resize {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::PaneResize, telar::SetPaneViewport>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
