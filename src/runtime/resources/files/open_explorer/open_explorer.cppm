export module telar.runtime.resources.files.open_explorer;

import telar.runtime.dispatch;
import telar.wire.files;

export namespace telar::runtime::resources::files {

  // Opens an explorer pane and keeps where it is.
  struct OpenExplorer {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::CreateExplorerPane, telar::KeepExplorer>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
