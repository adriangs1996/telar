module telar.runtime.resources.clients.notify;

import telar.runtime.resources.clients;

namespace telar::runtime::resources::clients {

  void Notify::run(Access access, const telar::ShowNotification& message) {
    Clients::notify(access.write<state::memory::Clients>(), access.client<state::memory::ClientSession>().id, message);
  }

}
