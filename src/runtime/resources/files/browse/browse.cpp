module telar.runtime.resources.files.browse;

import std;
import telar.runtime.resources.files.identity;

namespace telar::runtime::resources::files {

  void Browse::run(Directory& directory, Repository& /*repository*/, const telar::ListDirectory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
    directory.list(request, reply);
  }

  void Browse::run(Directory& directory, Repository& /*repository*/, const telar::MeasureDirectory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    directory.measure(request, context.cancellation(), reply);
  }

  void Browse::run(Directory& /*directory*/, Repository& repository, const telar::InspectFile& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    repository.inspect(request, context.cancellation(), reply);
  }

  void Browse::run(Directory& /*directory*/, Repository& /*repository*/, const telar::LocateHome& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
    reply.send(HomeLocated{.request_id = request.request_id, .path = accountHome()});
  }

}
