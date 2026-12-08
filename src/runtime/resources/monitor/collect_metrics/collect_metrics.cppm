export module telar.runtime.resources.monitor.collect_metrics;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.monitor.host_metrics;

export namespace telar::runtime::resources::monitor {

  // Keeps the host's metrics the worker read.
  struct CollectMetrics {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<MetricsRead>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::monitor::HostMetrics>>>;

    template <typename Metrics>
    [[tbc::generic]] inline static void run(Metrics& metrics, MetricsRead /*source*/, std::uint64_t /*identity*/, const Event& /*event*/) {
      metrics.collect();
    }
  };

}
