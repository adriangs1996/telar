export module telar.runtime.resources.history.import_entries;

import telar.runtime.dispatch;
import telar.wire.history;

export namespace telar::runtime::resources::history {

  // Imports a shell's own history.
  struct ImportEntries {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<dispatch::Control<telar::ImportHistory>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::history;
  };

}
