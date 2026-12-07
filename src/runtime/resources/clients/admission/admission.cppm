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
import telar.runtime.host.local_listener;
import telar.platform.error;

namespace telar::runtime {
  using namespace state::memory;
}

export {
  namespace telar::runtime {

    template <EventLoop Poller>
    class [[tbc::generic]] ClientAdmission {
    public:
      // Listens on `socket`; `locked` runs as LocalListener's does, before any client can reach it.
      ClientAdmission(tbc::mut_a<Poller> poller, tbc::mut_a<resources::Limits> limits, std::string_view socket, ds::Function<void()> locked = {});

      ~ClientAdmission();

      ClientAdmission(const ClientAdmission&) = delete;
      ClientAdmission& operator=(const ClientAdmission&) = delete;
      ClientAdmission(ClientAdmission&&) = delete;
      ClientAdmission& operator=(ClientAdmission&&) = delete;

      // Takes the connections waiting on the socket and starts their handshake, beside the
      // `clients` admitted.
      void accept(std::size_t clients);

      // Watches an admitted client's connection, by the identity `handle` the client table gave it.
      void watch(ClientSession& client, std::uint64_t handle);

      // Watches a client's connection for what it can do now: write while it has output, read
      // unless its reading paused.
      void follow(ClientSession& client);

      // Stops watching the connection of a client that is let go.
      void forget(const ClientSession& client) noexcept;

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

      // Drops the handshakes that took too long, and ends the listener's rest.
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
      LocalListener listener_;
      // Whether the listener's read interest is off while it rests after running out of descriptors.
      bool resting_ = false;
    };

    template <EventLoop Poller>
    inline ClientAdmission<Poller>::ClientAdmission(tbc::mut_a<Poller> poller, tbc::mut_a<resources::Limits> limits, std::string_view socket, ds::Function<void()> locked)
        : poller_(poller),
          limits_(limits),
          listener_(socket, std::move(locked)) {
      poller_.watch(listener_.descriptor(), Poller::template token<resources::clients::Listener>(0));
    }

    template <EventLoop Poller>
    inline void ClientAdmission<Poller>::accept(std::size_t clients) {
      constexpr unsigned accept_batch = 16;

      for (unsigned index = 0; index < accept_batch; ++index) {
        FileDescriptor descriptor;

        // A connection the runtime cannot take is no reason to stop it, and every pane with it.
        try {
          descriptor = listener_.accept();
        } catch (const SystemError&) {
          return;
        }

        if (!descriptor) {
          // Out of descriptors or memory, the listener rests until the next wake takes it back.
          if (listener_.waitDescriptor() < 0) {
            poller_.readInterest(listener_.descriptor(), Poller::template token<resources::clients::Listener>(0), false);
            resting_ = true;
          }

          return;
        }

        try {
          begin(clients, std::move(descriptor));
        } catch (const std::exception&) {
          return;
        }
      }
    }

    template <EventLoop Poller>
    inline void ClientAdmission<Poller>::watch(ClientSession& client, std::uint64_t handle) {
      client.event_identity = handle;
      if (handle > Poller::maximum_identity) {
        throw std::bad_alloc{};
      }

      poller_.watch(client.connection.descriptor(), Poller::template token<resources::clients::Connection>(handle));
    }

    template <EventLoop Poller>
    ClientAdmission<Poller>::~ClientAdmission() {
      clear();
    }

    template <EventLoop Poller>
    inline void ClientAdmission<Poller>::follow(ClientSession& client) {
      const auto token = Poller::template token<resources::clients::Connection>(client.event_identity);
      const bool enabled = client.connection.hasOutput();
      if (enabled != client.connection.flags().write_interest) {
        poller_.writeInterest(client.connection.descriptor(), token, enabled);
        client.connection.flagsMut().write_interest = enabled;
      }

      const bool readable = !client.connection.flags().read_paused;
      if (readable != client.connection.flags().read_interest) {
        poller_.readInterest(client.connection.descriptor(), token, readable);
        client.connection.flagsMut().read_interest = readable;
      }
    }

    template <EventLoop Poller>
    inline void ClientAdmission<Poller>::forget(const ClientSession& client) noexcept {
      poller_.remove(client.connection.descriptor());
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
      // The rest is shorter than the longest wait: the next wake ends it.
      if (resting_ && listener_.waitDescriptor() >= 0) {
        try {
          poller_.readInterest(listener_.descriptor(), Poller::template token<resources::clients::Listener>(0), true);
          resting_ = false;
        } catch (...) { // NOLINT(bugprone-empty-catch): a listener the poller cannot take back rests until the next wake
        }
      }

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
