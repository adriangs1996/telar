export module telar.runtime.resources.search.find_paths;

import telar.runtime.dispatch;
import telar.wire.editor;

export namespace telar::runtime::resources::search {

  // Finds paths by name.
  struct FindPaths {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::FindPaths>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
  };

}
