export module telar.runtime.resources.history.record_command;

import telar.runtime.dispatch;
import telar.runtime.resources.history.database;
import telar.runtime.state.memory.client_layouts;

namespace telar::runtime {
  using namespace state::memory;
}

export namespace telar::runtime::resources::history {

  // Keeps a command a pane's shell ran, once it ended.
  struct RecordCommand {
    using Triggers = dispatch::Triggers<dispatch::OnEvent<state::memory::events::CommandFinished>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
    using Access = dispatch::Access<dispatch::Writes<Database>>;

    template <Storage Store>
    [[tbc::generic]] inline static dispatch::DiskResult<> run(Store& database, const state::memory::events::CommandFinished& event) {
      return database.record(event.event);
    }
  };

}
