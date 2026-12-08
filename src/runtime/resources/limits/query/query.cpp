module telar.runtime.resources.limits.query;

import telar.runtime.resources.limits;

namespace telar::runtime::resources::limits {

  void Query::run(state::memory::ClientSession& client, const telar::QueryLimits& message) {
    Limits::query(client, message);
  }

}
