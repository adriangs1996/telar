module telar.runtime.resources.clients.notify;

import telar.runtime.resources.clients;

namespace telar::runtime::resources::clients {

  void Notify::run(state::memory::Clients& clients, state::memory::ClientSession& client, const telar::ShowNotification& message) {
    Clients::notify(clients, client.id, message);
  }

}
