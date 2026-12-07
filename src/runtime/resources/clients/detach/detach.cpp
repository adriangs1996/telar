module telar.runtime.resources.clients.detach;

import telar.runtime.resources.clients;

namespace telar::runtime::resources::clients {

  void Detach::run(Access access, const telar::DetachClient& message) {
    Clients::detach(access.write<state::memory::Clients>(), access.client<state::memory::ClientSession>().id, message);
  }

}
