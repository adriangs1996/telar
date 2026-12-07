export module telar.runtime.resources.workspaces.close_pane;

import telar.runtime.dispatch;
import telar.wire.pane_io;

export namespace telar::runtime::resources::workspaces {

  // Closes a pane and the layout around it.
  struct ClosePane {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ClosePane>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
