export module telar.runtime.resources.panes.send_input;

import telar.runtime.dispatch;
import telar.wire.pane_io;

export namespace telar::runtime::resources::panes {

  // Writes to a pane's program: keys, a command, a line of text.
  struct SendInput {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::PaneInput, telar::PaneCommand, telar::RunPaneCommand, dispatch::Control<telar::SendPaneText>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
