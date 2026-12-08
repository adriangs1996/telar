module telar.runtime.resources.clipboard.read;

import std;

namespace telar::runtime::resources::clipboard {

  void Read::run(HostClipboard<>& host, const state::memory::Clients& clients, state::memory::ClientSession& client, const telar::ReadRuntimeClipboard& message) {
    host.read(clients, client, message);
  }

}
