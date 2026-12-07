module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.monitor.host_metrics;

import telar.runtime.state.memory.clients;

import std;
import telar.tbc;

import telar.runtime.workers.request_worker;

import telar.runtime.resources.monitor.host_metrics.host_sampler;
import telar.wire.monitor;

import telar.wire.vocabulary;
import telar.wire.runtime;
import telar.platform.primitives;
import telar.clipboard;
import telar.runtime.host.host_metrics;
import telar.runtime.diagnostics.runtime_counters;

// metrics_service
export {
  namespace telar::runtime::resources::monitor {

    // Samples the host on the metrics worker. It owns its probe, built from the arguments; a reference
    // type as `Probe` lends one instead.
    // Kept whole: tests instantiate it with their own fake Probe (metrics_test's FakeHostMetrics).
    template <typename Probe>
      requires HostMetricsProbe<std::remove_reference_t<Probe>>
    class [[tbc::generic]] HostMetricsReader {
    public:
      using Request = resources::monitor::host_metrics::HostSampler;
      using Result = resources::monitor::host_metrics::HostSampler;

      template <typename... Arguments>
      inline explicit HostMetricsReader(Arguments&&... probe) noexcept
          : probe_(std::forward<Arguments>(probe)...) {}

      inline Result observe(const Request& previous) noexcept {
        auto next = previous;

        TELAR_DIAGNOSTIC(const auto started = std::chrono::steady_clock::now());
        if (const auto counters = probe_.read()) {
          next.apply(*counters);
        }

        TELAR_DIAGNOSTIC(next.recordSample(started, std::chrono::steady_clock::now()));

        return next;
      }

      inline void stop() noexcept {}

    private:
      Probe probe_;
    };

    // Kept whole: tests instantiate it with their own fake Probe (metrics_test's FakeHostMetrics).
    template <typename Probe>
      requires HostMetricsProbe<std::remove_reference_t<Probe>>
    class [[tbc::generic]] HostMetrics {
    public:
      using Clock = std::chrono::steady_clock;
      static constexpr auto sample_interval = std::chrono::seconds{2};

      template <typename... Arguments>
      inline explicit HostMetrics(Clock::time_point started, Arguments&&... probe)
          : worker_(std::in_place, std::forward<Arguments>(probe)...),
            next_sample_(started + sample_interval) {}

      inline std::chrono::nanoseconds tick(Clock::time_point now) {
        collect();
        if (now >= next_sample_) {
          next_sample_ = now + sample_interval;
          worker_.submit(sampler_);
        }

        return next_sample_ - now;
      }

      inline void collect() {
        worker_.collect([this](const resources::monitor::host_metrics::HostSampler& sample) {
          sampler_ = sample;
        });
      }

      inline void publish(state::memory::ClientSession& client) const {
        if (!client.subscribed || client.metrics_revision == sampler_.revision()) {
          return;
        }

        if (const auto& values = sampler_.latest()) {
          client.connection.send(SystemMetrics{
              .revision = sampler_.revision(),
              .cpu_percent = values->cpu_percent,
              .memory_used_decigib = values->memory_used_decigib,
              .has_battery = values->battery_percent.hasValue(),
              .battery_percent = values->battery_percent.valueOr(0),
              .cpu_count = values->cpu_count,
              .memory_total_decigib = values->memory_total_decigib,
          });
        }

        client.metrics_revision = sampler_.revision();
      }

      [[nodiscard]] inline int descriptor() const noexcept {
        return worker_.descriptor();
      }

#if TELAR_DIAGNOSTICS
      [[nodiscard]] inline const diagnostics::SystemCounters& diagnostics() const noexcept {
        return sampler_.diagnostics();
      }
#endif

    private:
      ObservationWorker<HostMetricsReader<Probe>> worker_;
      resources::monitor::host_metrics::HostSampler sampler_;
      Clock::time_point next_sample_;
    };

  }
}

export namespace telar::runtime::resources::monitor {

  // The host's metrics were read.
  struct MetricsRead {};

}
