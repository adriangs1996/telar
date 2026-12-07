module telar.runtime.resources.history.rewrite;

namespace telar::runtime::resources::history {

  void Rewrite::run(Database& database, const telar::RewriteHistory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    database.rewrite(request, reply);
  }

}
