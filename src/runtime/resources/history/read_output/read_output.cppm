export module telar.runtime.resources.history.read_output;

import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.history.database;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Reads the output a command of the history printed.
  struct ReadOutput {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ReadHistoryOutput>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
    using Access = dispatch::Access<dispatch::Writes<Database>>;

    template <Storage Store>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Store& database, const telar::ReadHistoryOutput& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      return database.readOutput(request, reply);
    }
  };

}
