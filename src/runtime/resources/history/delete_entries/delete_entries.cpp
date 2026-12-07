module telar.runtime.resources.history.delete_entries;

namespace telar::runtime::resources::history {

  void DeleteEntries::run(Database& database, const telar::DeleteHistory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    database.remove(request, reply);
  }

  void DeleteEntries::run(Database& database, const telar::DeleteHistoryCommand& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    database.removeCommand(request, reply);
  }

  void DeleteEntries::run(Database& database, const telar::PruneHistory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    database.prune(request, reply);
  }

}
