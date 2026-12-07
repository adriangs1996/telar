export module telar.runtime.resources.history.choose_entry;

import telar.runtime.dispatch;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Marks the entry of the history a person chose, which ranks it higher.
  struct ChooseEntry {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ChooseHistoryEntry>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
  };

}
