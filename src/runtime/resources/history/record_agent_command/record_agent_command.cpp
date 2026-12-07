module telar.runtime.resources.history.record_agent_command;

namespace telar::runtime::resources::history {

  void RecordAgentCommand::run(Database& database, const telar::ReportAgentCommand& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
    database.reportAgentCommand(request, context, reply);
  }

}
