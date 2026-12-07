module telar.runtime.resources.history.query;

namespace telar::runtime::resources::history {

  void Query::run(Database& database, const telar::QueryHistory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    database.query(request, reply, context.cancelled);
  }

}
