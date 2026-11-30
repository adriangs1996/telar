module;
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.plugins.service;

import std;
import telar.sys.posix;
import telar.tbc;

import telar.runtime.traffic.tap.protocol;

import telar.runtime.plugins.worker;
import telar.base.memory.allocators;
import telar.base.memory.containers;
import telar.runtime.host.signals;
import telar.runtime.plugins.tap_configuration;
import telar.runtime.traffic.control_backend;
import telar.runtime.traffic.tap.exchange;
import telar.base.ds;

// Interface: plugins/event_source.cppm
export {
  namespace telar::runtime::plugins {

    struct TapMetrics {
      std::uint64_t dropped_queue = 0;
      std::uint64_t dropped_bytes = 0;
      std::uint64_t timeouts = 0;
      std::uint64_t disabled = 0;
    };

    template <typename Source>
    concept EventSource = requires(Source& source, void (*consumer)(const EffectBatch&)) {
      { source.descriptor() } noexcept -> std::same_as<int>;
      { source.collect(consumer) } -> std::same_as<void>;
      { source.metrics() } noexcept -> std::same_as<TapMetrics>;
    };

    struct IgnoreEvents {
      [[nodiscard]] static constexpr int descriptor() noexcept {
        return -1;
      }

      [[nodiscard]] static constexpr TapMetrics metrics() noexcept {
        return {};
      }

      // Generic over the caller's consumer.
      template <typename Consumer>
      [[tbc::generic]] constexpr void collect(Consumer /*consumer*/) const noexcept {}
    };

  }
}

// Interface: plugins/service.cppm
export {
  namespace telar::runtime::plugins {

    // Proxy threads submit exchanges and the runtime collects results while the trust monitor revokes
    // workers: the workers are fixed once built, and what changes after is atomic or a synchronized
    // channel, so every borrow the service lends stays valid whatever is done through it.
    //
    // Send and Sync, as Rust's `unsafe impl` would say:
    // - memory_ is a ConcurrentMemory; budget_ counts atomically; results_ is a channel that locks,
    //   activated before any thread starts; cancellation_ is emplaced before any thread starts and
    //   is atomic and a pipe after.
    // - workers_ is filled by the constructor and never changed after, so every thread only reads
    //   it, and each Worker is Send and Sync.
    // - trust_path_ is written by watchTrust before the monitor starts and only read after;
    //   trust_monitor_ is the owner's alone, as watchTrust and stop run on its thread, and stop
    //   joins the monitor before any member is destroyed.
    // - next_event_ and stopped_ are atomic.
    class [[tbc::shared]] [[tbc::send]] [[tbc::sync]] Service {
    public:
      explicit Service(ConcurrentMemory& memory, std::span<const ServiceSpec> specifications, std::string_view executable, std::string_view trace_prefix = {}, traffic::PackagePort* traffic = nullptr);

      ~Service();

      Service(const Service&) = delete;
      Service& operator=(const Service&) = delete;
      Service(Service&&) = delete;
      Service& operator=(Service&&) = delete;

      void watchTrust(std::string_view path);

      void stop() noexcept;

      bool listening() const noexcept;

      int descriptor() const noexcept;

      void submit(CapturedExchange& captured) noexcept;

      // Generic over the caller's consumer; takes it itself, as the lambdas callers pass build it in place.
      template <typename Consumer>
      [[tbc::generic]] void collect(Consumer consumer) {
        results_.collect([&](const auto& result) {
          const std::size_t index = result.package_index;
          if (index < workers_.size() && !workers_[index]->revoked() && result.authorized(workers_[index]->specification())) {
            consumer(result.batch());
          }
        });
      }

      TapMetrics metrics() const noexcept;

      std::size_t heldBytes() const noexcept;

    private:
      void refreshTrust() noexcept;

      ConcurrentMemory& memory_;
      TapBudget budget_;
      ResultQueue<ConcurrentMemory> results_;
      ds::Option<CancellationSignal> cancellation_;
      // Workers report to the queue, budget and cancellation above, so the service is pinned.
      tbc::val_self<ds::Vec<ds::Box<Worker<>, ConcurrentMemory>, ConcurrentMemory>> workers_;
      FixedText<PATH_MAX> trust_path_;
      std::jthread trust_monitor_;
      std::atomic<std::uint64_t> next_event_{1};
      std::atomic<bool> stopped_{false};
    };

    class ShutdownGuard {
    public:
      explicit ShutdownGuard(Service& service) noexcept;

      ~ShutdownGuard();

      ShutdownGuard(const ShutdownGuard&) = delete;
      ShutdownGuard& operator=(const ShutdownGuard&) = delete;
      ShutdownGuard(ShutdownGuard&&) = delete;
      ShutdownGuard& operator=(ShutdownGuard&&) = delete;

    private:
      Service& service_;
    };

  }
}
