export module telar.runtime.plugins.tap_configuration;

import std;
import telar.lua;
import telar.sys.posix;
import telar.tbc;

import telar.config.client;
import telar.plugins;

import telar.platform.fs;
import telar.platform.paths;

import telar.runtime.traffic.tap.exchange;
import telar.runtime.traffic.tap.protocol;
import telar.wire.vocabulary;
import telar.platform.primitives;
import telar.platform.error;
import telar.base.text;
import telar.base.memory.allocators;
import telar.platform.net;
import telar.base.ds;

// Interface: plugins/action_encoder.cppm
export {
  namespace telar::runtime::plugins {

    class ActionEncoder {
    public:
      explicit ActionEncoder(config::RetainedActionValidator& validator);

      std::span<const Byte> encode(const lua::Value& result);

    private:
      // Validates and encodes one action; static, so a call takes the validator and the output apart.
      static bool append(config::RetainedActionValidator& validator, const lua::Value& value, std::span<Byte>& output);

      static void tag(ActionTag value, std::span<Byte>& output);

      // A directional action: its kind, as the configuration names it, and the direction it goes.
      struct Directional {
        std::string_view kind;
        std::string_view direction;
      };

      static void directional(Directional action, std::span<Byte>& output);

      static void builtin(std::string_view name, std::span<Byte>& output);

      static void text(std::string_view value, std::span<Byte>& output);

      static void notification(const lua::Value& value, std::span<Byte>& output);

      config::RetainedActionValidator& validator_;
      ds::Array<Byte, ActionProtocol::maximum_bytes> storage_{};
    };

  }
}

// Interface: plugins/package_snapshots.cppm
export {
  namespace telar::runtime::plugins {

    template <Allocator Memory>
    class PackageSnapshots {
    public:
      explicit PackageSnapshots(Memory& memory) noexcept;

      Package copy(const Package& package, std::size_t index);

      [[nodiscard]] std::string_view path() const noexcept;

    private:
      Memory& memory_;
      ds::Option<TemporaryDirectory> directory_;
    };

    extern template class PackageSnapshots<Memory>;
    extern template class PackageSnapshots<ConcurrentMemory>;

  }
}

// Interface: plugins/pipe_stream.cppm
export {
  namespace telar::runtime::plugins {

    template <typename Wait>
    concept PipeWait = requires(Wait& wait, int descriptor, short events) {
      { wait.active() } noexcept -> std::same_as<bool>;
      { wait.ready(descriptor, events) } noexcept -> std::same_as<bool>;
    };

    struct BlockingPipeWait {
      [[nodiscard]] static constexpr bool active() noexcept {
        return true;
      }

      [[nodiscard]] static constexpr bool ready(int /*descriptor*/, short /*events*/) noexcept {
        return true;
      }
    };

    // The descriptors a pipe stream reads from and writes to.
    struct PipeEnds {
      int input;
      int output;
    };

    // Generic over the caller's wait, and called for every frame a tap worker exchanges.
    template <PipeWait Wait = BlockingPipeWait>
    class [[tbc::generic]] PipeStream {
    public:
      inline explicit PipeStream(PipeEnds ends, Wait wait = {}) noexcept
          : input_(ends.input),
            output_(ends.output),
            wait_(std::move(wait)) {}

      inline Wait& waitMut() noexcept {
        return wait_;
      }

      inline const Wait& wait() const noexcept {
        return wait_;
      }

      inline StreamResult read(std::span<std::uint8_t> destination) noexcept {
        while (wait_.active()) {
          [[tbc::unsafe("read writes at most destination.size() bytes into destination")]] const auto count = ::read(input_, destination.data(), destination.size());
          if (count < 0 && sys::lastError() == EINTR) {
            continue;
          }

          if (count < 0 && socketWouldBlock(sys::lastError()) && wait_.ready(input_, POLLIN)) {
            continue;
          }

          if (count < 0) {
            return {.state = StreamResult::State::failed};
          }

          if (count == 0) {
            return {.state = StreamResult::State::ended};
          }

          return {.state = StreamResult::State::data, .bytes = static_cast<std::size_t>(count)};
        }

        return {.state = StreamResult::State::failed};
      }

      inline void write(std::span<const std::uint8_t> prefix, std::span<const std::uint8_t> payload) {
        ds::Array vectors{
            iovec{.iov_base = tbc::raw(const_cast<std::uint8_t*>(prefix.data())), .iov_len = prefix.size()},   // NOLINT(cppcoreguidelines-pro-type-const-cast): writev's iovec takes a mutable base it only reads
            iovec{.iov_base = tbc::raw(const_cast<std::uint8_t*>(payload.data())), .iov_len = payload.size()}, // NOLINT(cppcoreguidelines-pro-type-const-cast): writev's iovec takes a mutable base it only reads
        };

        std::size_t first = 0;

        while (first < vectors.size()) {
          if (!wait_.active()) {
            throw SystemError{"Wait for tap pipe"};
          }

          const auto pending = vectors.view().subspan(first);
          [[tbc::unsafe("writev reads the pending.size() iovecs of pending, each naming iov_len bytes of prefix or payload")]] const auto count = ::writev(output_, pending.data(), static_cast<int>(pending.size()));
          if (count < 0 && sys::lastError() == EINTR) {
            continue;
          }

          if (count < 0 && socketWouldBlock(sys::lastError()) && wait_.ready(output_, POLLOUT)) {
            continue;
          }

          if (count <= 0) {
            throw SystemError{"Write tap frame", count == 0 ? EPIPE : sys::lastError()};
          }

          auto consumed = static_cast<std::size_t>(count);

          while (first < vectors.size() && consumed >= vectors[first].iov_len) {
            consumed -= vectors[first].iov_len;
            ++first;
          }

          if (first < vectors.size()) {
            auto& partial = vectors.atMut(first);

            [[tbc::unsafe("partial.iov_base names partial.iov_len bytes of prefix or payload, and the loop above stops at the first vector consumed does not cover, so consumed is below iov_len")]] {
              partial.iov_base = static_cast<std::uint8_t*>(partial.iov_base) + consumed;
            }

            partial.iov_len -= consumed;
          }
        }
      }

    private:
      int input_;
      int output_;
      Wait wait_;
    };

    template <PipeWait Wait = BlockingPipeWait>
    PipeStream(int input, int output, Wait wait = {}) -> PipeStream<Wait>;

  }
}

// Interface: plugins/restart_window.cppm
export {
  namespace telar::runtime::plugins {

    class RestartWindow {
    public:
      bool record(std::chrono::milliseconds now) noexcept;

    private:
      ds::Array<std::chrono::milliseconds, Limits::restarts> restarts_{};
      std::size_t count_ = 0;
    };

  }
}

// Interface: plugins/tap_budget.cppm
export {
  namespace telar::runtime::plugins {

    class TapBudget {
    public:
      class Charge {
      public:
        explicit Charge(CaptureQuota& quota, std::size_t bytes) noexcept;

        ~Charge();

        Charge(const Charge&) = delete;
        Charge& operator=(const Charge&) = delete;

        Charge(Charge&& other) noexcept;
        Charge& operator=(Charge&&) = delete;

      private:
        CaptureQuota& quota_;
        std::size_t bytes_;
      };

      explicit TapBudget(std::size_t limit = Limits::held_bytes) noexcept;

      ds::Option<Charge> charge(std::size_t bytes) noexcept;

      std::size_t used() const noexcept;

      std::uint64_t dropped() const noexcept;

    private:
      CaptureQuota quota_;
      std::atomic<std::uint64_t> dropped_{0};
    };

  }
}

// Interface: plugins/shared_exchange.cppm
export {
  namespace telar::runtime::plugins {

    struct SharedExchange {
      explicit SharedExchange(TapBudget::Charge held, std::uint64_t id, CapturedExchange captured) noexcept;

      static std::size_t capturedBytes(const CapturedExchange& exchange) noexcept;

      TapBudget::Charge charge;
      std::uint64_t event_id;
      CapturedExchange exchange;
    };

  }
}

// Interface: plugins/tap_configuration.cppm
export {
  namespace telar::runtime::plugins {

    template <Allocator Memory>
    class TapConfiguration {
    public:
      // Generic over the caller's environment.
      template <EnvironmentLookup Environment>
      [[tbc::generic]] explicit TapConfiguration(Memory& memory, std::string_view directory, std::span<const ConfiguredPlugin> configured, const Environment& environment)
          : snapshots_(memory) {
        if (directory.empty()) {
          return;
        }

        const auto trust = loadTrust(memory, environment);
        const PackageRegistry registry{memory, directory, configured};

        for (const auto& package : registry.packages()) {
          const auto granted = trust.granted(package.manifest.id.view(), package.digest);
          const auto allowed = [&](Capability capability) {
            return package.manifest.capabilities.contains(capability) && granted.contains(capability);
          };
          if (!allowed(Capability::proxy_tap) && std::ranges::none_of(ServiceSpec::traffic_capabilities, allowed)) {
            continue;
          }

          if (count_ == specifications_.size()) {
            throw std::invalid_argument{"Too many tap plugins"};
          }

          const auto copied = snapshots_.copy(package, count_);
          auto& specification = specifications_.atMut(count_);

          specification.package_index = static_cast<std::uint8_t>(count_);
          specification.plugin_id = stableId(copied.manifest.id.view());
          specification.digest = copied.digest;
          specification.generation = initial_generation;
          specification.name = copied.manifest.id;
          specification.declared = copied.manifest.capabilities;
          specification.granted = granted;
          ds::String<Memory> entry{memory, copied.root.view()};

          entry.push('/');
          entry.append(copied.manifest.entry.view());
          specification.entry.assign(entry);
          ++count_;
        }
      }

      [[nodiscard]] std::span<const ServiceSpec> specifications() const noexcept;

    private:
      template <EnvironmentLookup Environment>
      [[tbc::generic]] static TrustStore loadTrust(Memory& memory, const Environment& environment) {
        return TrustStore::load(memory, Paths::trust(memory, environment));
      }

      static constexpr std::uint64_t initial_generation = 1;
      PackageSnapshots<Memory> snapshots_;
      ds::Array<ServiceSpec, Limits::workers> specifications_;
      std::size_t count_ = 0;
    };

    extern template class TapConfiguration<Memory>;
    extern template class TapConfiguration<ConcurrentMemory>;

    template <Allocator Memory, EnvironmentLookup Environment>
    TapConfiguration(Memory& memory, std::string_view directory, std::span<const ConfiguredPlugin> configured, const Environment& environment) -> TapConfiguration<Memory>;

  }
}
