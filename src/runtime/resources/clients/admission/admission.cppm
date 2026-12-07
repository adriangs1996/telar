module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.clients.admission;

import std;
import telar.tbc;

import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;

import telar.runtime.host.event_loop;
import telar.runtime.transport.connection;

import telar.wire.vocabulary;
import telar.wire.nvim;
import telar.platform.primitives;
import telar.runtime.terminal.control;
import telar.config.runtime;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.runtime.resources.limits;

namespace telar::runtime {
  using namespace state::memory;
}

export {
  namespace telar::runtime {

    template <EventLoop Poller>
    class ClientAdmission {
    public:
      explicit ClientAdmission(Poller& poller, resources::Limits& limits);

      ~ClientAdmission();

      ClientAdmission(const ClientAdmission&) = delete;
      ClientAdmission& operator=(const ClientAdmission&) = delete;
      ClientAdmission(ClientAdmission&&) = delete;
      ClientAdmission& operator=(ClientAdmission&&) = delete;

      void begin(std::size_t clients, FileDescriptor descriptor);

      // Generic over the caller's admission, a callable; the handshake advances in the implementation unit.
      template <typename Admit>
      [[tbc::generic]] inline void event(const Event& event, const Admit& admit) {
        auto descriptor = advance(event);
        if (!descriptor) {
          return;
        }

        try {
          admit(std::move(descriptor.getMut()));
        } catch (const std::exception&) { // NOLINT(bugprone-empty-catch): a client the runtime cannot admit is closed with its descriptor; the others carry on
        }
      }

      void expire(std::chrono::steady_clock::time_point now) noexcept;

      void clear() noexcept;

    private:
      // Advances the handshake an event names; the descriptor of the client it accepts, if any.
      ds::Option<FileDescriptor> advance(const Event& event);

      [[nodiscard]] std::uint64_t token(std::size_t slot) const noexcept;

      void drop(std::size_t slot) noexcept;

      static constexpr std::size_t capacity = 16;
      ds::Array<ds::Option<ClientHandshake>, capacity> pending_;
      ds::Array<std::uint64_t, capacity> generations_{};
      std::size_t count_ = 0;
      Poller& poller_;
      resources::Limits& limits_;
    };

    extern template class ClientAdmission<NativeEventLoop<ConcurrentMemory>>;

  }
}
