module telar.runtime.resources.files.query_touches;

import std;

namespace telar::runtime::resources::files {

  void QueryTouches::run(Touches& touches, const telar::QueryTouches& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
    touches.answer(request, reply);
  }

}
