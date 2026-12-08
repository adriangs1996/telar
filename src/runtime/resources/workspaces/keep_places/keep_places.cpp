module telar.runtime.resources.workspaces.keep_places;

namespace telar::runtime::resources::workspaces {

  void KeepPlaces::run(ClientLayouts& layouts, state::memory::ClientSession& /*client*/, const telar::KeepPlaces& request) {
    layouts.keepPlaces(request);
  }

  void KeepPlaces::run(ClientLayouts& layouts, state::memory::ClientSession& client, const telar::QueryPlaces& request) {
    layouts.publishPlaces(request.request_id, client);
  }

}
