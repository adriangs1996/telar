module telar.runtime.resources.clients.detach;

import telar.runtime.resources.clients;

namespace telar::runtime::resources::clients {

  void Detach::run(state::memory::Clients& clients, state::memory::ClientSession& client, const telar::DetachClient& message) {
    Clients::detach(clients, client.id, message);
  }

}
