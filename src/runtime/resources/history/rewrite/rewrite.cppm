export module telar.runtime.resources.history.rewrite;

import telar.runtime.dispatch;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Rewrites what the history recorded of entries.
  struct Rewrite {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::RewriteHistory>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
  };

}
