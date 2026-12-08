export module telar.runtime.resources.clients.drop_unreachable;

import std;
import telar.tbc;
import telar.runtime.dispatch;
import telar.runtime.resources.clients;
import telar.runtime.resources.clients.admission;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::clients {

  // Lets go of a client that could not be answered, or that left: what the workers still do for
  // it is dropped, every resource that keeps something for it lets go of it (ClientDropped), and
  // its connection closes.
  struct DropUnreachable {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::ClientUnreachable>>;
    using Announces = dispatch::Announces<state::memory::events::ClientDropped>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<state::memory::Clients>, dispatch::Calls<dispatch::Of<resources::clients::Admission>>, dispatch::Calls<dispatch::Workers>>;

    template <typename Admission, typename Workers, typename Announce>
    [[tbc::generic]] inline static void run(state::memory::Clients& clients, Admission& admission, Workers& workers, const state::memory::events::ClientUnreachable& event, const Announce& announce) {
      auto* client = clients.find(event.client);
      if (client == nullptr) {
        return;
      }

      workers.cancel(event.client);
      client->connection.flagsMut().closing = true;
      announce(state::memory::events::ClientDropped{.client = event.client});
      resources::Clients::abandon(clients, event.client);
      if (const auto* leaving = clients.find(event.client)) {
        admission.forget(*leaving);
      }

      clients.erase(event.client);
    }
  };

}
