module telar.runtime.resources.clients.list;

import telar.runtime.resources.clients;

namespace telar::runtime::resources::clients {

  void List::run(Access access, const telar::QueryClients& message) {
    Clients::list(access.write<state::memory::Clients>(), access.client<state::memory::ClientSession>().id, message);
  }

}
