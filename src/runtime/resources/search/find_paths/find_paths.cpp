module telar.runtime.resources.search.find_paths;

import std;

namespace telar::runtime::resources::search {

  void FindPaths::run(Paths<ConcurrentMemory>& paths, state::memory::ClientSession& client, const telar::FindPaths& request) {
    if (!paths.tryQuery(client.id, request, client.connection)) {
      paths.submit(client.id, request);
    }
  }

}
