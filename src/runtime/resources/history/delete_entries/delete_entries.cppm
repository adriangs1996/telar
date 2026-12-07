export module telar.runtime.resources.history.delete_entries;

import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.history.database;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Deletes entries of the history: some, those of a command, or the old ones.
  struct DeleteEntries {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::DeleteHistory>, dispatch::Control<telar::DeleteHistoryCommand>, dispatch::Control<telar::PruneHistory>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
    using Access = dispatch::Access<dispatch::Writes<Database>>;

    template <Storage Store>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Store& database, const telar::DeleteHistory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      return database.remove(request, reply);
    }

    template <Storage Store>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Store& database, const telar::DeleteHistoryCommand& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      return database.removeCommand(request, reply);
    }

    template <Storage Store>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Store& database, const telar::PruneHistory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      return database.prune(request, reply);
    }
  };

}
