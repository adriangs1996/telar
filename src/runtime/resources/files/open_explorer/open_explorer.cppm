export module telar.runtime.resources.files.open_explorer;

import telar.runtime.dispatch;
import telar.wire.files;

export namespace telar::runtime::resources::files {

  // Opens an explorer pane. Opening places the pane in a workspace: it runs in the runtime until
  // the workspaces' interface does it.
  struct OpenExplorer {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::CreateExplorerPane>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
