export module telar.runtime.resources.workspaces.change_tabs;

import telar.runtime.dispatch;
import telar.wire.layout;

export namespace telar::runtime::resources::workspaces {

  // Creates, renames, closes, moves, holds and launches a workspace's tabs.
  struct ChangeTabs {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::CreateTab, telar::RenameTab, telar::CloseTab, telar::MoveTab, telar::HoldTab, dispatch::Control<telar::LaunchTab>>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
