export module telar.runtime.resources.history.query_workspaces;

import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.history.database;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Lists the workspaces the history has commands of.
  struct QueryWorkspaces {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::QueryHistoryWorkspaces>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
    // Writes, though it answers a read: the query changes the reader lane's caches (its
    // connection, index and rows), which a const Database, Sync for tbc, may not change.
    using Access = dispatch::Access<dispatch::Writes<Database>>;

    template <Storage Store>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Store& database, const telar::QueryHistoryWorkspaces& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      return database.workspaces(request, reply);
    }
  };

}
