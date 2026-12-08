module;
#include "telar_base/diagnostics/config.hpp"

export module telar.runtime.resources.clients.serve;

import std;
import telar.tbc;
import telar.base.diagnostics;
import telar.base.memory.allocators;
import telar.platform.primitives;
import telar.runtime.diagnostics.line;
import telar.runtime.diagnostics.runtime_counters;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.resources.clients;
import telar.runtime.resources.clients.admission;
import telar.runtime.resources.clients.delivery;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.runtime.transport.connection;
import telar.wire.vocabulary;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::clients {

  // Reads a client's requests and writes what it is owed: when its connection is ready, and on
  // every wake, which also lets go of a client that closed once its last bytes left. A client
  // that fails to read or write is let go.
  struct Serve {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<Connection>, dispatch::OnInterval<dispatch::each_wake_ms, dispatch::Phase::serve>>;
    using Announces = dispatch::Announces<state::memory::events::ClientUnreachable>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<state::memory::Clients>, dispatch::Calls<dispatch::Of<resources::clients::Admission>>, dispatch::Calls<dispatch::Of<ClientWriter>>, dispatch::Calls<dispatch::Requests>, dispatch::Calls<ConcurrentMemory>, dispatch::Counts<diagnostics::RuntimeCounters>>;
    using Clock = std::chrono::steady_clock;

    template <typename Admission, typename Writer, typename Requests, typename Announce>
    [[tbc::generic]] inline static void run(state::memory::Clients& clients, Admission& admission, Writer& writer, Requests& requests, ConcurrentMemory& memory, [[maybe_unused]] diagnostics::RuntimeCounters& counters, Connection /*source*/, std::uint64_t handle, const Event& event, const Announce& announce) {
      auto* client = clients.findHandle(handle);
      if (client == nullptr || client->connection.descriptor() != event.descriptor) {
        TELAR_DIAGNOSTIC(diagnostics::accumulate(counters.stale_client_messages));
        return;
      }

      const auto identity = client->id;

      try {
        if (event.kind == EventKind::readable) {
          if (client->connection.flags().read_paused) {
            return;
          }

          if (!client->connection.read()) {
            announce(state::memory::events::ClientUnreachable{.client = identity});
            return;
          }

          receive(clients, requests, memory, identity);
        } else {
          writer.write(clients, identity, Clock::now());
        }

        if (auto* current = clients.find(identity)) {
          admission.follow(*current);
        }
      } catch (const std::exception&) {
        announce(state::memory::events::ClientUnreachable{.client = identity});
      }
    }

    // How soon a client needs the loop again.
    template <typename Admission, typename Writer, typename Requests, typename Announce>
    [[tbc::generic]] inline static std::chrono::nanoseconds run(state::memory::Clients& clients, Admission& admission, Writer& writer, Requests& requests, ConcurrentMemory& memory, [[maybe_unused]] diagnostics::RuntimeCounters& counters, Clock::time_point now, const Announce& announce) {
      auto timeout = std::chrono::nanoseconds::max();

      for (std::size_t slot = 0; slot < clients.items().size(); ++slot) {
        const auto* listed = clients.items()[slot];
        if (listed == nullptr) {
          continue;
        }

        const auto identity = listed->id;

        if (listed->connection.flags().closing && !listed->connection.hasOutput()) {
          announce(state::memory::events::ClientUnreachable{.client = identity});
          continue;
        }

        try {
          if (listed->connection.flags().closing) {
            auto& closing = requireClient(clients, identity);

            writer.close(closing);
            admission.follow(closing);
            continue;
          }

          if (listed->connection.flags().buffered_requests && !listed->connection.flags().read_paused) {
            receive(clients, requests, memory, identity);
            timeout = std::chrono::nanoseconds::zero();
          }

          timeout = std::min(timeout, writer.write(clients, identity, now));
          admission.follow(requireClient(clients, identity));
        } catch (const std::exception&) {
          announce(state::memory::events::ClientUnreachable{.client = identity});
        }
      }

      return timeout;
    }

  private:
    // The client's frames leave its connection while their requests run, so a request can change
    // any client, its own included, without touching the bytes it was decoded from.
    template <typename Requests>
    [[tbc::generic]] inline static void receive(state::memory::Clients& clients, Requests& requests, ConcurrentMemory& memory, std::uint64_t identity) {
      telar::runtime::Connection<ConcurrentMemory>::Frames frames{memory};

      requireClient(clients, identity).connection.exchange(frames);
      bool remaining = false;

      try {
        remaining = telar::runtime::Connection<ConcurrentMemory>::dispatch(
            frames,
            [&] {
              const auto* client = clients.find(identity);

              return client != nullptr && !client->connection.flags().read_paused;
            },
            [&](std::span<const Byte> payload, DecodeStorage& storage) {
              if (!requireClient(clients, identity).connection.flags().closing) {
                requests.run(identity, payload, storage);
              }
            }
        );
      } catch (...) {
        if (auto* client = clients.find(identity)) {
          client->connection.exchange(frames);
        }

        throw;
      }

      if (auto* client = clients.find(identity)) {
        client->connection.exchange(frames);
        client->connection.flagsMut().buffered_requests = remaining;
      }
    }
  };

}
