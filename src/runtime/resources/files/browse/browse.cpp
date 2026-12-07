module telar.runtime.resources.files.browse;

import std;
import telar.runtime.resources.files.identity;

namespace telar::runtime::resources::files {

  void Browse::run(Directory& /*directory*/, Repository& /*repository*/, const telar::LocateHome& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
    reply.send(HomeLocated{.request_id = request.request_id, .path = accountHome()});
  }

}
