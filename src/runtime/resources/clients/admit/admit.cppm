export module telar.runtime.resources.clients.admit;

import std;
import telar.tbc;
import telar.base.ds;
import telar.base.memory.allocators;
import telar.platform.primitives;
import telar.runtime.dispatch;
import telar.runtime.host.event_loop;
import telar.runtime.host.process_probe;
import telar.runtime.resources.clients;
import telar.runtime.resources.clients.admission;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::clients {

  // Advances a connection's handshake; one it accepts becomes a client, its connection watched.
  struct Admit {
    using Triggers = dispatch::Triggers<dispatch::OnReadable<Handshake>>;
    using Announces = dispatch::Announces<state::memory::events::ClientUnreachable>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Calls<dispatch::Of<resources::clients::Admission>>, dispatch::Writes<state::memory::Clients>, dispatch::Calls<ConcurrentMemory>, dispatch::Reads<ProcessInspector>>;

    template <typename Admission, typename Announce>
    [[tbc::generic]] inline static void run(Admission& admission, state::memory::Clients& clients, ConcurrentMemory& memory, const ProcessInspector& inspector, Handshake /*source*/, std::uint64_t identity, const Event& event, const Announce& announce) {
      admission.event(identity, event, [&](FileDescriptor descriptor) {
        const auto client_id = clients.nextId();
        auto client = ds::makeBox<state::memory::ClientSession>(memory, memory, client_id, std::move(descriptor));

        client.getMut().connection.flagsMut().negotiated = true;
        client.getMut().peer_identity = inspector.peer(client->connection.descriptor());
        const auto handle = clients.insert(client_id, std::move(client));

        try {
          admission.watch(requireClient(clients, client_id), handle);
        } catch (...) {
          announce(state::memory::events::ClientUnreachable{.client = client_id});
          throw;
        }
      });
    }
  };

}
