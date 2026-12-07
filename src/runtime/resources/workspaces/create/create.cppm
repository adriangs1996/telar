export module telar.runtime.resources.workspaces.create;

import telar.runtime.dispatch;
import telar.wire.layout;

export namespace telar::runtime::resources::workspaces {

  // Creates a workspace.
  struct Create {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::CreateWorkspace>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
