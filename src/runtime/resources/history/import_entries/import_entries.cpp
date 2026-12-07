module telar.runtime.resources.history.import_entries;

namespace telar::runtime::resources::history {

  void ImportEntries::run(Database& database, const telar::ImportHistory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    database.importEntries(request, reply);
  }

}
