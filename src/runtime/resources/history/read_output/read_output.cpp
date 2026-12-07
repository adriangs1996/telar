module telar.runtime.resources.history.read_output;

namespace telar::runtime::resources::history {

  void ReadOutput::run(Database& database, const telar::ReadHistoryOutput& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    database.readOutput(request, reply);
  }

}
