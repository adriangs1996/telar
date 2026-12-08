export module telar.runtime.resources.history.choose_entry;

import telar.base.memory.allocators;
import telar.runtime.dispatch;
import telar.runtime.resources.history.database;
import telar.runtime.transport.connection;
import telar.runtime.workers.background_executor;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Marks the entry of the history a person chose, which ranks it higher.
  struct ChooseEntry {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ChooseHistoryEntry>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
    using Access = dispatch::Access<dispatch::Writes<Database>>;

    template <Storage Store>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Store& database, const telar::ChooseHistoryEntry& request, EncodedReply<ConcurrentMemory>& reply, const RequestContext& /*context*/) {
      return database.choose(request, reply);
    }
  };

}
