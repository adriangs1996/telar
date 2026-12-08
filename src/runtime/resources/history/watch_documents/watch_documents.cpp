module telar.runtime.resources.history.watch_documents;

import std;
import telar.wire.runtime;
import telar.wire.vocabulary;
import telar.base.ds;

namespace telar::runtime::resources::history {

  void WatchDocuments::run(state::memory::ClientSession& client, const telar::WatchHtml& request) {
    client.watches_html = request.watch ? ds::Option<std::uint64_t>{request.id} : ds::Option<std::uint64_t>{};
    client.connection.send(RequestCompleted{.request_id = request.request_id});
  }

}
