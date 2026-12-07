module telar.runtime.resources.clients.list;

import telar.runtime.resources.clients;

namespace telar::runtime::resources::clients {

  void List::run(state::memory::Clients& clients, state::memory::ClientSession& client, const telar::QueryClients& message) {
    Clients::list(clients, client.id, message);
  }

}
