module telar.runtime.resources.history.choose_entry;

namespace telar::runtime::resources::history {

  void ChooseEntry::run(Access access, const telar::ChooseHistoryEntry& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    access.write<Database>().choose(request, reply);
  }

}
