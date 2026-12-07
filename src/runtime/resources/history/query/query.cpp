module telar.runtime.resources.history.query;

namespace telar::runtime::resources::history {

  void Query::run(Access access, const telar::QueryHistory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    access.write<Database>().query(request, reply, context.cancelled);
  }

}
