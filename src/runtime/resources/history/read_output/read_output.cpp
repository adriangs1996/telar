module telar.runtime.resources.history.read_output;

namespace telar::runtime::resources::history {

  void ReadOutput::run(Access access, const telar::ReadHistoryOutput& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext&) {
    access.write<Database>().readOutput(request, reply);
  }

}
