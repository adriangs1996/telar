export module telar.runtime.resources.history.record_agent_command;

import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.history.database;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.wire.agents;

export namespace telar::runtime::resources::history {

  // Keeps a command an agent reported, once agents/report checked the pane that reported it.
  struct RecordAgentCommand {
    using Triggers = dispatch::Triggers<dispatch::OnPassed<dispatch::Control<telar::ReportAgentCommand>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
    using Access = dispatch::Access<dispatch::Writes<Database>>;

    template <Storage Store>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Store& database, const telar::ReportAgentCommand& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& context) {
      return database.reportAgentCommand(request, context, reply);
    }
  };

}
