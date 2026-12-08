export module telar.runtime.resources.monitor.read_metrics;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.monitor.host_metrics;

export namespace telar::runtime::resources::monitor {

  // Asks the worker to read the host's metrics when they are due.
  struct ReadMetrics {
    using Triggers = dispatch::Triggers<dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::settle>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::monitor::HostMetrics>>>;

    template <typename Metrics>
    [[tbc::generic]] inline static std::chrono::nanoseconds run(Metrics& metrics, std::chrono::steady_clock::time_point now) {
      return metrics.tick(now);
    }
  };

}
