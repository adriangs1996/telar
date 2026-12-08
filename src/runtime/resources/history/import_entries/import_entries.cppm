export module telar.runtime.resources.history.import_entries;

import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.history.database;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Imports a shell's own history.
  struct ImportEntries {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ImportHistory>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
    using Access = dispatch::Access<dispatch::Writes<Database>>;

    template <Storage Store>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Store& database, const telar::ImportHistory& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      return database.importEntries(request, reply);
    }
  };

}
