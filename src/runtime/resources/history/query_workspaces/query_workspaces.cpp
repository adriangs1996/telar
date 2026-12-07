module telar.runtime.resources.history.query_workspaces;

namespace telar::runtime::resources::history {

  void QueryWorkspaces::run(Access access, const telar::QueryHistoryWorkspaces& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    access.write<Database>().workspaces(request, reply);
  }

}
