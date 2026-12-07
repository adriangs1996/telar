module telar.runtime.resources.history.choose_entry;

namespace telar::runtime::resources::history {

  void ChooseEntry::run(Database& database, const telar::ChooseHistoryEntry& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    database.choose(request, reply);
  }

}
