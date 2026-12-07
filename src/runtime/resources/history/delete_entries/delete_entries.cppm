export module telar.runtime.resources.history.delete_entries;

import telar.runtime.dispatch;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Deletes entries of the history: some, those of a command, or the old ones.
  struct DeleteEntries {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::DeleteHistory>, dispatch::Control<telar::DeleteHistoryCommand>, dispatch::Control<telar::PruneHistory>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
  };

}
