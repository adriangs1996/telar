module telar.runtime.resources.history.record_command;

namespace telar::runtime::resources::history {

  void RecordCommand::run(Database& database, const state::memory::events::CommandFinished& event) {
    database.record(event.event);
  }

}
