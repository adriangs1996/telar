export module telar.runtime.resources.monitor.query;

import telar.runtime.dispatch;
import telar.wire.monitor;

export namespace telar::runtime::resources::monitor {

  // Reads the monitor: the host and telar's processes.
  struct Query {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::QueryMonitor>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
