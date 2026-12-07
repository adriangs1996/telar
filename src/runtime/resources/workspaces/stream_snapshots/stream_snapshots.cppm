export module telar.runtime.resources.workspaces.stream_snapshots;

import telar.runtime.dispatch;
import telar.wire.layout;

export namespace telar::runtime::resources::workspaces {

  // Sends a client the snapshot of a tab or a workspace.
  struct StreamSnapshots {
    using Triggers = dispatch::Triggers<dispatch::OnRequest<telar::RequestTabSnapshot, telar::RequestWorkspaceSnapshot>>;
    static constexpr dispatch::Thread thread = dispatch::Thread::loop;
  };

}
