export module telar.runtime.resources.limits.query;

import telar.runtime.dispatch;
import telar.wire.runtime;

export namespace telar::runtime::resources::limits {

  // Lists the limits the runtime reached.
  struct Query {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::QueryLimits>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
