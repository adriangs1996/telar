export module telar.runtime.resources.history.query;

import telar.runtime.dispatch;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Searches the command history.
  struct Query {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::QueryHistory>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
  };

}
