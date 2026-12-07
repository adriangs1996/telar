module telar.runtime.resources.history.import_entries;

namespace telar::runtime::resources::history {

  void ImportEntries::run(Access access, const telar::ImportHistory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    access.write<Database>().importEntries(request, reply);
  }

}
