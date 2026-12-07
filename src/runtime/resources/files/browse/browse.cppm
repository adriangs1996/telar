export module telar.runtime.resources.files.browse;

import telar.runtime.dispatch;
import telar.wire.files;

export namespace telar::runtime::resources::files {

  // Lists, measures and inspects directories and files.
  struct Browse {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::ListDirectory, telar::MeasureDirectory, telar::InspectFile, telar::LocateHome>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::workers;
  };

}
