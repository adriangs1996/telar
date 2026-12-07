export module telar.runtime.resources.history.watch;

import telar.runtime.dispatch;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Subscribes the client to the history's changes.
  struct Watch {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::WatchHistory>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
