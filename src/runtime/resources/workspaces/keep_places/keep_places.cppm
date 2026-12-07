export module telar.runtime.resources.workspaces.keep_places;

import telar.runtime.dispatch;
import telar.runtime.state.memory.client_layouts;
import telar.runtime.state.memory.clients;
import telar.wire.files;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::workspaces {

  // Keeps the places a person goes back to, and lists them.
  struct KeepPlaces {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::KeepPlaces, telar::QueryPlaces>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
    using Access = dispatch::Access<dispatch::Writes<ClientLayouts>, dispatch::RequestingClient<state::memory::ClientSession>>;

    static void run(ClientLayouts& layouts, state::memory::ClientSession& client, const telar::KeepPlaces& request);

    static void run(ClientLayouts& layouts, state::memory::ClientSession& client, const telar::QueryPlaces& request);
  };

}
