module telar.runtime.resources.clients.attach;

import telar.base.text.utf8;

namespace telar::runtime::resources::clients {

  void Attach::run(Access access, const telar::RequestRuntimeState& message) {
    auto& client = access.client<state::memory::ClientSession>();
    if (client.identity != 0 && client.identity != message.client_identity) {
      throw EncodingError{"Subscribed client identity cannot change"};
    }

    if (client.subscribed) {
      return;
    }

    client.identity = message.client_identity;
    client.subscribed = true;
    client.workspace_revision = 0;
    client.agent_snapshot_requested = true;
  }

}
