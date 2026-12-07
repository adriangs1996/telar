module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

export module telar.runtime.resources.clients.admission;

import std;
import telar.platform.net;
import telar.sys.posix;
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
import telar.runtime.resources.limits;
import telar.runtime.resources.clients;

namespace telar::runtime {
  using namespace state::memory;
}

export {
  namespace telar::runtime {

    template <EventLoop Poller>
    class [[tbc::generic]] ClientAdmission {
    public:
      explicit ClientAdmission(tbc::mut_a<Poller> poller, tbc::mut_a<resources::Limits> limits);

      ~ClientAdmission();

      ClientAdmission(const ClientAdmission&) = delete;
      ClientAdmission& operator=(const ClientAdmission&) = delete;
      ClientAdmission(ClientAdmission&&) = delete;
      ClientAdmission& operator=(ClientAdmission&&) = delete;

      void begin(std::size_t clients, FileDescriptor descriptor);

      // Generic over the caller's admission, a callable; the handshake advances in the implementation unit.
      template <typename Admit>
      [[tbc::generic]] inline void event(std::uint64_t identity, const Event& event, const Admit& admit) {
        auto descriptor = advance(identity, event);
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
      ds::Option<FileDescriptor> advance(std::uint64_t identity, const Event& event);

      [[nodiscard]] std::uint64_t token(std::size_t slot) const noexcept;

      void drop(std::size_t slot) noexcept;

      static constexpr std::size_t capacity = 16;
      ds::Array<ds::Option<ClientHandshake>, capacity> pending_;
      ds::Array<std::uint64_t, capacity> generations_{};
      std::size_t count_ = 0;
      tbc::mut_a<Poller> poller_;
      tbc::mut_a<resources::Limits> limits_;
    };

    template <EventLoop Poller>
    inline ClientAdmission<Poller>::ClientAdmission(tbc::mut_a<Poller> poller, tbc::mut_a<resources::Limits> limits)
        : poller_(poller),
          limits_(limits) {}

    template <EventLoop Poller>
    ClientAdmission<Poller>::~ClientAdmission() {
      clear();
    }

    template <EventLoop Poller>
    inline void ClientAdmission<Poller>::begin(std::size_t clients, FileDescriptor descriptor) {
      constexpr std::size_t maximum_clients = client_capacity;
      std::size_t reserved = 0;

      for (const auto& pending : pending_) {
        reserved += static_cast<std::size_t>(pending && pending->reservesClient());
      }

      const auto requested = clients + reserved + 1;
      const bool refused = requested > maximum_clients;
      if (refused) {
        limits_.report({.name = "clients.max_clients", .noun = "clients", .value = maximum_clients, .requested = requested, .route = {}});
      }

      for (std::size_t slot = 0; slot < capacity; ++slot) {
        if (pending_[slot] || generations_[slot] >= (Poller::maximum_identity / capacity) - 1) {
          continue;
        }

        ++generations_.atMut(slot);
        pending_.atMut(slot).emplace(std::move(descriptor), refused);
        ++count_;
        try {
          poller_.watch(pending_[slot]->descriptor(), token(slot));
        } catch (...) {
          drop(slot);
          throw;
        }

        return;
      }

      limits_.report({.name = "clients.max_pending_handshakes", .noun = "handshakes", .value = capacity, .requested = {}, .route = {}});
    }

    template <EventLoop Poller>
    inline void ClientAdmission<Poller>::expire(std::chrono::steady_clock::time_point now) noexcept {
      if (count_ == 0) {
        return;
      }

      for (std::size_t slot = 0; slot < capacity; ++slot) {
        if (pending_[slot] && pending_[slot]->expired(now)) {
          drop(slot);
        }
      }
    }

    template <EventLoop Poller>
    inline void ClientAdmission<Poller>::clear() noexcept {
      for (std::size_t slot = 0; slot < capacity; ++slot) {
        if (pending_[slot]) {
          drop(slot);
        }
      }
    }

    template <EventLoop Poller>
    inline ds::Option<FileDescriptor> ClientAdmission<Poller>::advance(std::uint64_t identity, const Event& event) {
      const auto slot = identity % capacity;
      if (!pending_[slot] || event.token != token(slot) || event.descriptor != pending_[slot]->descriptor()) {
        return ds::none;
      }

      try {
        if (event.kind == EventKind::readable) {
          pending_.atMut(slot).getMut().read();
        }

        pending_.atMut(slot).getMut().write();
        switch (pending_[slot]->stage()) {
        case ClientHandshake::Stage::accepted: {
          poller_.remove(pending_[slot]->descriptor());
          auto descriptor = pending_.atMut(slot).getMut().takeDescriptor();

          pending_.atMut(slot).reset();
          --count_;
          return descriptor;
        }
        case ClientHandshake::Stage::rejected:
          drop(slot);
          break;
        case ClientHandshake::Stage::reply:
          poller_.readInterest(pending_[slot]->descriptor(), event.token, false);
          poller_.writeInterest(pending_[slot]->descriptor(), event.token, true);
          break;
        case ClientHandshake::Stage::prefix:
        case ClientHandshake::Stage::hello:
          break;
        }
      } catch (const std::exception&) {
        if (pending_[slot]) {
          drop(slot);
        }
      }

      return ds::none;
    }

    template <EventLoop Poller>
    inline std::uint64_t ClientAdmission<Poller>::token(std::size_t slot) const noexcept {
      return Poller::template token<resources::clients::Handshake>((generations_[slot] * capacity) + slot);
    }

    template <EventLoop Poller>
    inline void ClientAdmission<Poller>::drop(std::size_t slot) noexcept {
      poller_.remove(pending_[slot]->descriptor());
      pending_.atMut(slot).reset();
      --count_;
    }

  }
}
