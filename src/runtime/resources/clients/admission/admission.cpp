module;
#include "telar_base/diagnostics/config.hpp"
#include "telar_platform/trace_macro.hpp"

module telar.runtime.resources.clients.admission;

import telar.platform.net;
import telar.base.ds;
import telar.runtime.host.stream_read_buffer;
import telar.runtime.resources.limits;
import telar.sys.posix;

namespace telar::runtime {
  using namespace state::memory;
}

namespace telar::runtime {

  template <EventLoop Poller>
  ClientAdmission<Poller>::ClientAdmission(Poller& poller, resources::Limits& limits)
      : poller_(poller),
        limits_(limits) {}

  template <EventLoop Poller>
  ClientAdmission<Poller>::~ClientAdmission() {
    clear();
  }

  template <EventLoop Poller>
  void ClientAdmission<Poller>::begin(std::size_t clients, FileDescriptor descriptor) {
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
      if (pending_[slot] || generations_[slot] >= (maximum_event_identity / capacity) - 1) {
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
  void ClientAdmission<Poller>::expire(std::chrono::steady_clock::time_point now) noexcept {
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
  void ClientAdmission<Poller>::clear() noexcept {
    for (std::size_t slot = 0; slot < capacity; ++slot) {
      if (pending_[slot]) {
        drop(slot);
      }
    }
  }

  template <EventLoop Poller>
  ds::Option<FileDescriptor> ClientAdmission<Poller>::advance(const Event& event) {
    const auto slot = eventIdentity(event.token) % capacity;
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
  std::uint64_t ClientAdmission<Poller>::token(std::size_t slot) const noexcept {
    return eventToken(EventSource::handshake, (generations_[slot] * capacity) + slot);
  }

  template <EventLoop Poller>
  void ClientAdmission<Poller>::drop(std::size_t slot) noexcept {
    poller_.remove(pending_[slot]->descriptor());
    pending_.atMut(slot).reset();
    --count_;
  }

  template class ClientAdmission<NativeEventLoop<ConcurrentMemory>>;

}
