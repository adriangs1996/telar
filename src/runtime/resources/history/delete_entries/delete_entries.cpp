module telar.runtime.resources.history.delete_entries;

namespace telar::runtime::resources::history {

  void DeleteEntries::run(Access access, const telar::DeleteHistory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    access.write<Database>().remove(request, reply);
  }

  void DeleteEntries::run(Access access, const telar::DeleteHistoryCommand& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    access.write<Database>().removeCommand(request, reply);
  }

  void DeleteEntries::run(Access access, const telar::PruneHistory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    access.write<Database>().prune(request, reply);
  }

}
