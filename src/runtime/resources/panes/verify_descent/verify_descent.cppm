export module telar.runtime.resources.panes.verify_descent;

import telar.runtime.dispatch;
import telar.wire.pane_io;

export namespace telar::runtime::resources::panes {

  // Tells whether a process descends from a pane's shell.
  struct VerifyDescent {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::VerifyPaneDescent>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
