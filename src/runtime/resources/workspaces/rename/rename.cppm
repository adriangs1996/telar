export module telar.runtime.resources.workspaces.rename;

import telar.runtime.dispatch;
import telar.wire.layout;

export namespace telar::runtime::resources::workspaces {

  // Renames a workspace.
  struct Rename {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::RenameWorkspace>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
