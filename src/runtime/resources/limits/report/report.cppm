export module telar.runtime.resources.limits.report;

import telar.runtime.dispatch;
import telar.wire.runtime;

export namespace telar::runtime::resources::limits {

  // Takes a limit a client reached.
  struct Report {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ReportLimit>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
