module telar.runtime.resources.history.rewrite;

namespace telar::runtime::resources::history {

  void Rewrite::run(Access access, const telar::RewriteHistory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    access.write<Database>().rewrite(request, reply);
  }

}
