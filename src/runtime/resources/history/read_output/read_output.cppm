export module telar.runtime.resources.history.read_output;

import telar.runtime.dispatch;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Reads the output a command of the history printed.
  struct ReadOutput {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ReadHistoryOutput>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
  };

}
