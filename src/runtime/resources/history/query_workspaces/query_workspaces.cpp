module telar.runtime.resources.history.query_workspaces;

namespace telar::runtime::resources::history {

  void QueryWorkspaces::run(Database& database, const telar::QueryHistoryWorkspaces& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    database.workspaces(request, reply);
  }

}
